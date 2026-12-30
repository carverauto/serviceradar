defmodule ServiceRadarWebNGWeb.InterfaceLiveTest do
  # Writes to shared tables; keep serial to avoid deadlocks in CNPG-backed tests.
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.AgentConfig.ConfigInvalidator
  alias ServiceRadar.AgentConfig.DependencyDispatcher
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Repo
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceRuntime

  @moduletag :web_ng_shared_fixture_db

  defmodule InterfaceRates do
    @moduledoc false

    def query("in:timeseries_metrics metric_type:sysmon.network " <> query, _opts) do
      rates(query, [{"network.packets_recv", 5.0}, {"network.packets_sent", 13.0}])
    end

    def query("in:snmp_metrics " <> query, _opts) do
      rates(query, [{"ifInOctets", 0.0}, {"ifHCInOctets", 27.0}, {"ifHCOutOctets", 19.0}])
    end

    def query(query, opts), do: ServiceRadarWebNG.SRQL.query(query, opts)

    defp rates(query, samples) do
      rows =
        for {name, rate} <- samples, query =~ name do
          %{"series" => name, "timestamp" => "2025-04-03T00:30:00Z", "value" => rate}
        end

      {:ok, %{"results" => rows}}
    end
  end

  defmodule DeadRenderRecordingSRQL do
    @moduledoc false

    def query(query, opts) do
      caller =
        case Process.get(:"$callers") do
          callers when is_list(callers) and callers != [] -> List.last(callers)
          _ -> self()
        end

      if pid = Application.get_env(:serviceradar_web_ng, :test_srql_recorder_pid) do
        send(pid, {:recorded_srql, query})
      else
        send(caller, {:recorded_srql, query})
      end

      ServiceRadarWebNG.SRQL.query(query, opts)
    end
  end

  defp use_dead_render_recorder do
    old_mod = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    old_pid = Application.fetch_env(:serviceradar_web_ng, :test_srql_recorder_pid)

    on_exit(fn ->
      case old_mod do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end

      case old_pid do
        {:ok, pid} -> Application.put_env(:serviceradar_web_ng, :test_srql_recorder_pid, pid)
        :error -> Application.delete_env(:serviceradar_web_ng, :test_srql_recorder_pid)
      end
    end)

    Application.put_env(:serviceradar_web_ng, :test_srql_recorder_pid, self())
    Application.put_env(:serviceradar_web_ng, :srql_module, DeadRenderRecordingSRQL)
  end

  defp collect_recorded_srql(acc \\ []) do
    receive do
      {:recorded_srql, query} -> collect_recorded_srql([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp use_interface_rates do
    old = Application.fetch_env(:serviceradar_web_ng, :srql_module)

    on_exit(fn ->
      case old do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    Application.put_env(:serviceradar_web_ng, :srql_module, InterfaceRates)
  end

  defp polling_target(id, host) do
    %{rows: [[profile]]} =
      Repo.query!(
        """
        WITH created AS (
          INSERT INTO platform.snmp_profiles (name, is_default)
          SELECT $1, true WHERE NOT EXISTS (SELECT 1 FROM platform.snmp_profiles WHERE is_default)
          RETURNING id
        )
        SELECT id FROM created UNION ALL SELECT id FROM platform.snmp_profiles WHERE is_default
        """,
        [id]
      )

    %{rows: [[target]]} =
      Repo.query!(
        "INSERT INTO platform.snmp_targets (name, host, snmp_profile_id) VALUES ($1, $2, $3) RETURNING id",
        [id, host, profile]
      )

    target
  end

  @error_catalog [%{"name" => "ifInErrors", "oid" => "1.3.6.1.2.1.2.2.1.14", "data_type" => "counter"}]

  @octet_catalog [%{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10", "data_type" => "counter"}]

  @out_errors %{"name" => "ifOutErrors", "oid" => "1.3.6.1.2.1.2.2.1.20", "data_type" => "counter"}

  defp polled_names(id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT o.name FROM platform.snmp_oid_configs o
        JOIN platform.snmp_targets t ON t.id = o.snmp_target_id WHERE t.host = $1 ORDER BY o.name
        """,
        ["#{id}.example.test"]
      )

    List.flatten(rows)
  end

  defp put_catalog(id, uid, metrics) do
    Repo.update_all(
      from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid),
      set: [available_metrics: metrics]
    )
  end

  defp poll_counter(id, uid, name, index) do
    target = polling_target(id, "#{id}.example.test")

    Repo.query!(
      "INSERT INTO platform.snmp_oid_configs (oid, name, snmp_target_id) VALUES ($1, $2, $3)",
      ["1.3.6.1.2.1.2.2.1.14.#{index}", "#{name}::#{uid}", target]
    )

    target
  end

  defp drop_polled_errors(id, uid) do
    Repo.query!(
      """
      DELETE FROM platform.snmp_oid_configs
      WHERE name = $1 AND snmp_target_id IN (SELECT id FROM platform.snmp_targets WHERE host = $2)
      """,
      ["ifInErrors::#{uid}", "#{id}.example.test"]
    )
  end

  defp patch_settings(user, settings, attrs) do
    {:ok, token, _claims} = Guardian.create_access_token(user)
    data = %{"type" => "interface_setting", "id" => settings.id, "attributes" => attrs}

    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> patch("/api/v2/interface-settings/#{settings.id}", %{"data" => data})
  end

  # A Sysmon port that an independent SNMP target already polls.
  defp polled_host_port(id, uid, index) do
    host = "#{id}.example.test"

    Repo.insert_all("discovered_interfaces", [
      %{
        timestamp: ~U[2100-02-01 00:00:00Z],
        device_id: id,
        interface_uid: uid,
        if_index: index,
        if_name: "testport",
        device_ip: host,
        metadata: %{"source" => "sysmon"}
      }
    ])

    target = poll_counter(id, uid, "ifInErrors", index)

    fn ->
      %{rows: [[count]]} =
        Repo.query!("SELECT count(*) FROM platform.snmp_oid_configs WHERE snmp_target_id = $1", [target])

      count == 1
    end
  end

  # Runs the real invalidator with its push sent here and its timer held.
  defp capture_config_requests do
    parent = self()
    previous = Application.get_env(:serviceradar_core, :config_invalidation_sync)
    running = Process.whereis(ConfigInvalidator)
    if running, do: Process.unregister(ConfigInvalidator)
    Application.put_env(:serviceradar_core, :config_invalidation_sync, false)

    on_exit(fn ->
      Application.put_env(:serviceradar_core, :config_invalidation_sync, previous)
      if running && Process.alive?(running), do: Process.register(running, ConfigInvalidator)
    end)

    workers = Module.concat(__MODULE__, ConfigWorkers)
    start_supervised!({Task.Supervisor, name: workers})

    start_supervised!(
      {ConfigInvalidator,
       name: ConfigInvalidator,
       task_supervisor: workers,
       cache: fn _type -> :ok end,
       push: fn type, scope -> send(parent, {:pushed, type, scope}) end,
       schedule: fn _message, _delay -> :ok end}
    )
  end

  # How many SNMP refreshes were requested since the last call, and their merged scope.
  defp config_requests do
    wait_until(fn -> Task.Supervisor.children(DependencyDispatcher.TaskSupervisor) == [] end)
    %{slots: %{snmp: slot}} = :sys.get_state(ConfigInvalidator)
    send(ConfigInvalidator, {:fire, :snmp, slot.timer})
    assert_receive {:pushed, :snmp, scope}
    wait_until(fn -> :sys.get_state(ConfigInvalidator).slots == %{} end)
    {slot.coalesced, scope}
  end

  defp wait_until(done?, attempts \\ 200) do
    cond do
      done?.() ->
        :ok

      attempts == 0 ->
        flunk("config requests did not settle")

      true ->
        Process.sleep(10)
        wait_until(done?, attempts - 1)
    end
  end

  defp combined_rates(html) do
    [series] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[phx-hook=TimeseriesCombinedChart]")
      |> LazyHTML.attribute("data-series")

    series
    |> Jason.decode!()
    |> Enum.map(fn %{"label" => label, "unit" => unit, "points" => [%{"v" => rate}]} -> {label, unit, rate} end)
    |> Enum.sort()
  end

  setup %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()

    %{
      conn: log_in_user(conn, user),
      user: user,
      scope: ServiceRadarWebNG.Accounts.Scope.for_user(user)
    }
  end

  describe "interface details page" do
    setup %{conn: conn} do
      device_uid = "test-device-interface-#{System.unique_integer([:positive])}"
      interface_uid = "test-interface-#{System.unique_integer([:positive])}"

      # Insert test device
      Repo.insert_all("ocsf_devices", [
        %{
          uid: device_uid,
          type_id: 0,
          hostname: "test-host",
          is_available: true,
          first_seen_time: ~U[2100-01-01 00:00:00Z],
          last_seen_time: ~U[2100-01-01 00:00:00Z]
        }
      ])

      # Insert test interface
      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-01-01 00:00:00Z],
          device_id: device_uid,
          interface_uid: interface_uid,
          if_name: "eth0",
          if_descr: "Test Ethernet Interface",
          if_type_name: "ethernetCsmacd",
          if_oper_status: 1,
          if_admin_status: 1,
          speed_bps: 1_000_000_000,
          if_index: 1,
          available_metrics: [
            %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10", "category" => "traffic"},
            %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16", "category" => "traffic"},
            %{"name" => "ifInErrors", "oid" => "1.3.6.1.2.1.2.2.1.14", "category" => "errors"}
          ]
        }
      ])

      {:ok, conn: conn, device_uid: device_uid, interface_uid: interface_uid}
    end

    test "renders interface details", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, _lv, html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      assert html =~ "eth0"
      assert html =~ "Test Ethernet Interface"
    end

    test "shows status badges", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Status renders as a package badge, not a daisy `.badge`.
      assert has_element?(view, "span.sr-ui-badge", ~r/^\s*Up\s*$/)
    end

    test "can toggle favorite", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Click favorite button
      html =
        view
        |> element("[phx-click=toggle_favorite]")
        |> render_click()

      # Toggle action should keep the control interactive.
      assert html =~ "phx-click=\"toggle_favorite\""
    end

    test "can toggle metrics collection", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Find and click a metric toggle
      view
      |> element("button[phx-click=toggle_metric][phx-value-metric='ifInOctets']")
      |> render_click()

      html = render(view)
      assert html =~ "Collecting" or html =~ "Enabled"
    end

    test "host interfaces can select, persist and clear agent charts without SNMP discovery", %{
      conn: conn,
      scope: scope,
      device_uid: device_uid
    } do
      use_interface_rates()
      uid = "ifindex:38"

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-01-02 00:00:00Z],
          device_id: device_uid,
          interface_uid: uid,
          if_name: "testnic",
          if_index: 38,
          metadata: %{"source" => "sysmon"},
          available_metrics: []
        }
      ])

      path = ~p"/devices/#{device_uid}/interfaces/#{uid}"
      {:ok, view, html} = live(conn, path)

      assert html =~ "Sysmon"
      refute html =~ "Available metrics unknown"
      refute html =~ "Run a discovery scan"
      refute has_element?(view, "[phx-click=open_metric_modal]")

      for name <- ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent) do
        assert has_element?(view, "button[phx-click=toggle_metric][phx-value-metric='#{name}'][aria-pressed=false]")
      end

      {:ok, _settings} =
        InterfaceSettings.upsert(device_uid, uid, %{metrics_enabled: true}, scope: scope)

      {:ok, view, _html} = live(conn, path)

      for metric <- ~w(network.bytes_recv network.bytes_sent) do
        selector = "button[phx-click=toggle_metric][phx-value-metric='#{metric}']"
        assert has_element?(view, selector <> "[aria-pressed=true]")
        view |> element(selector) |> render_click()
        assert has_element?(view, selector <> "[aria-pressed=false]")
      end

      toggle = "button[phx-click=toggle_metric][phx-value-metric='network.packets_recv']"
      view |> element(toggle) |> render_click()
      assert has_element?(view, toggle <> "[aria-pressed=true]")
      {:ok, reloaded, _html} = live(conn, path)
      assert has_element?(reloaded, toggle <> "[aria-pressed=true]")
      reloaded |> element("[phx-click=open_group_modal]") |> render_click()
      assert has_element?(reloaded, "input[name='group[metrics][network.packets_recv]']")

      reloaded
      |> element("#chart-group-form")
      |> render_submit(%{
        "group" => %{
          "id" => "",
          "name" => "Packet rates",
          "metrics" => %{"network.packets_recv" => "true", "network.packets_sent" => "true"}
        }
      })

      assert has_element?(reloaded, "[phx-click=delete_group]")
      reloaded |> element("[phx-click=toggle_favorite]") |> render_click()
      {:ok, grouped, _html} = live(conn, path)
      html = render_async(grouped)
      assert html =~ "Packet rates"

      rates = combined_rates(html)
      assert rates == [{"Inbound Packets", "count_per_sec", 5.0}, {"Outbound Packets", "count_per_sec", 13.0}]
      refute has_element?(grouped, "[phx-hook=TimeseriesChart]")

      sent = "button[phx-click=toggle_metric][phx-value-metric='network.packets_sent']"
      assert has_element?(grouped, toggle <> "[aria-pressed=true]")
      assert has_element?(grouped, sent <> "[aria-pressed=true]")

      viewer_conn = log_in_user(build_conn(), AshTestHelpers.viewer_user_fixture())
      {:ok, viewer, _} = live(viewer_conn, path)
      assert has_element?(viewer, toggle <> "[disabled]")
      refute has_element?(viewer, "[phx-click=delete_group]:not([disabled])")

      grouped |> element("[phx-click=delete_group]") |> render_click()
      refute has_element?(grouped, "[phx-click=delete_group]")
      refute has_element?(grouped, "[phx-hook=TimeseriesCombinedChart]")
      assert has_element?(grouped, "[phx-hook=TimeseriesChart][data-unit=count_per_sec]")

      for selector <- [toggle, sent] do
        assert has_element?(grouped, selector <> "[aria-pressed=true]")
        grouped |> element(selector) |> render_click()
        assert has_element?(grouped, selector <> "[aria-pressed=false]")
      end
    end

    test "editing a chart group keeps its hidden counters hidden and shows only added ones", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:88"
      _polled? = polled_host_port(id, uid, 88)
      packets = ["network.packets_recv", "network.packets_sent"]

      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        [%{"name" => name, "metrics" => members}] = settings.metric_groups
        {name, members, Enum.sort(settings.sysmon_metrics_selected)}
      end

      save = fn opener, group ->
        view |> element("[phx-click=open_group_modal]" <> opener) |> render_click()
        view |> form("#chart-group-form", group: group) |> render_submit()
      end

      save.(":not([phx-value-group_id])", %{name: "Packets", metrics: Map.new(packets, &{&1, "true"})})
      assert stored.() == {"Packets", packets, packets}

      view |> element("button[phx-click=toggle_metric][phx-value-metric='network.packets_sent']") |> render_click()

      save.("[phx-value-group_id]", %{name: "Packet rates"})
      assert stored.() == {"Packet rates", packets, ["network.packets_recv"]}
      refute has_element?(view, "[phx-hook=TimeseriesCombinedChart]")
      assert has_element?(view, "[phx-hook=TimeseriesChart][data-unit=count_per_sec]")

      save.("[phx-value-group_id]", %{metrics: %{"network.bytes_recv" => "true"}})

      assert stored.() ==
               {"Packet rates", ["network.bytes_recv" | packets], ["network.bytes_recv", "network.packets_recv"]}
    end

    test "an edit from an older tab keeps the choices saved since it loaded", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: port_uid
    } do
      use_interface_rates()
      uid = "ifindex:89"

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-02-01 00:00:00Z],
          device_id: id,
          interface_uid: uid,
          if_index: 89,
          if_name: "testport",
          metadata: %{"source" => "sysmon"}
        }
      ])

      open = fn uid ->
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        view
      end

      stored = fn uid ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings
      end

      toggle = fn view, name ->
        view |> element("button[phx-click=toggle_metric][phx-value-metric='#{name}']") |> render_click()
      end

      save_group = fn view, group -> render_submit(view, "save_group", %{"group" => group}) end
      groups = fn -> uid |> stored.() |> Map.fetch!(:metric_groups) |> Enum.map(& &1["name"]) |> Enum.sort() end
      charted = fn -> Enum.sort(stored.(uid).sysmon_metrics_selected) end

      [older, newer] = [open.(uid), open.(uid)]
      toggle.(newer, "network.bytes_recv")
      toggle.(older, "network.packets_recv")
      assert charted.() == ["network.bytes_recv", "network.packets_recv"]

      toggle.(newer, "network.bytes_recv")
      assert charted.() == ["network.packets_recv"]

      save_group.(older, %{"id" => "", "name" => "Older", "metrics" => %{"network.packets_sent" => "true"}})
      assert charted.() == ["network.packets_recv", "network.packets_sent"]

      save_group.(newer, %{"id" => "", "name" => "Newer", "metrics" => %{"network.packets_recv" => "true"}})
      assert groups.() == ["Newer", "Older"]

      [%{"id" => group_id}] = Enum.filter(stored.(uid).metric_groups, &(&1["name"] == "Older"))
      render_click(newer, "delete_group", %{"group_id" => group_id})
      assert groups.() == ["Newer"]

      edit = %{"id" => group_id, "name" => "Revived", "metrics" => %{"network.packets_sent" => "true"}}
      assert save_group.(older, edit) =~ "Failed to save chart group"
      assert render_click(older, "delete_group", %{"group_id" => group_id}) =~ "Failed to delete chart group"
      assert groups.() == ["Newer"]

      [older, newer] = [open.(port_uid), open.(port_uid)]

      for {view, name} <- [{newer, "ifInErrors"}, {older, "ifOutOctets"}] do
        limit = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => "5"}
        params = Map.merge(limit, %{"name" => name, "enabled" => "true"})
        assert render_submit(view, "save_metric_settings", %{"metric" => params}) =~ "Metric settings saved"
      end

      port = stored.(port_uid)
      assert Enum.sort(port.metrics_selected) == ["ifInErrors", "ifOutOctets"]
      assert port.metric_thresholds |> Map.keys() |> Enum.sort() == ["ifInErrors", "ifOutOctets"]
    end

    test "a bulk enable skips ports without discovered counters and saves the others", %{
      scope: scope,
      device_uid: id,
      interface_uid: port_uid
    } do
      use_interface_rates()
      host_uid = "ifindex:90"

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-02-01 00:00:00Z],
          device_id: id,
          interface_uid: host_uid,
          if_index: 90,
          if_name: "testport",
          metadata: %{"source" => "sysmon"}
        }
      ])

      inferred_uid = "ifindex:91"
      uids = MapSet.new([port_uid, host_uid, inferred_uid])

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: scope,
          device_uid: id,
          favorited_interfaces: MapSet.new(),
          selected_interfaces: uids,
          metrics_enabled_interfaces: MapSet.new(),
          network_interfaces: [
            %{"interface_uid" => port_uid, "if_index" => 1, "available_metrics" => @octet_catalog},
            %{"interface_uid" => host_uid, "if_index" => 90, "metadata" => %{"source" => "sysmon"}},
            %{"interface_uid" => inferred_uid, "if_index" => 91, "inferred_from_metrics" => true}
          ]
        }
      }

      apply_bulk =
        &(socket |> InterfaceRuntime.open_bulk_edit() |> InterfaceRuntime.apply_bulk_edit(&1, InterfaceRates))

      enabled = apply_bulk.(%{"action" => "enable_metrics"})
      assert enabled.assigns.flash["info"] =~ "2 interface(s) enabled"
      assert enabled.assigns.flash["info"] =~ "1 skipped"
      assert enabled.assigns.metrics_enabled_interfaces == MapSet.new([port_uid, host_uid])
      assert {:ok, nil} = InterfaceSettings.get_by_interface(id, inferred_uid, scope: scope, not_found_error?: false)

      favorited = apply_bulk.(%{"action" => "favorite"})
      assert favorited.assigns.favorited_interfaces == uids
    end

    test "a counter submitted twice through the API is stored once and turns off with one click", %{
      conn: conn,
      scope: scope,
      user: user,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:109"
      polled? = polled_host_port(id, uid, 109)
      packets = "network.packets_recv"
      {:ok, settings} = InterfaceSettings.upsert(id, uid, %{favorited: true}, scope: scope)

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings.sysmon_metrics_selected
      end

      store_repeated = fn ->
        Repo.update_all(
          from(s in "interface_settings", where: s.device_id == ^id and s.interface_uid == ^uid),
          set: [sysmon_metrics_selected: [packets, packets]]
        )
      end

      submits = [
        fn ->
          user |> patch_settings(settings, %{"sysmon_metrics_selected" => [packets, packets]}) |> json_response(200)
          assert stored.() == [packets]
        end,
        fn ->
          attrs = %{sysmon_metrics_selected: [packets, packets]}
          {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
          assert stored.() == [packets]
        end,
        store_repeated
      ]

      for submit <- submits do
        submit.()
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        assert view |> element("#sysmon-interface-metrics") |> render() =~ "1 of 4 selected"
        view |> element("button[phx-click=toggle_metric][phx-value-metric='#{packets}']") |> render_click()
        assert view |> element("#sysmon-interface-metrics") |> render() =~ "0 of 4 selected"
        assert stored.() == []
        assert polled?.()
      end
    end

    test "clearing host charts leaves a separately configured polling target intact", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:47"
      host = "#{id}.example.test"

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-02-01 00:00:00Z],
          device_id: id,
          interface_uid: uid,
          if_index: 47,
          if_name: "testport",
          device_ip: host,
          metadata: %{"source" => "host_inventory"}
        }
      ])

      target = polling_target(id, host)
      oid = ["1.3.6.1.2.1.2.2.1.14.47", "ifInErrors::#{uid}", target]
      Repo.query!("INSERT INTO platform.snmp_oid_configs (oid, name, snmp_target_id) VALUES ($1, $2, $3)", oid)

      for enabled <- [true, false] do
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, %{metrics_enabled: enabled}, scope: scope)

        assert %{rows: [[true]]} =
                 Repo.query!("SELECT EXISTS(SELECT 1 FROM platform.snmp_oid_configs WHERE snmp_target_id = $1)", [
                   target
                 ])
      end
    end

    test "agent chart choices never reach SNMP polling after a catalog is discovered", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:52"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      polled? = polled_host_port(id, uid, 52)

      group = %{"id" => "host-group", "name" => "Host packet group", "metrics" => ["network.packets_recv"]}

      {:ok, _} =
        InterfaceSettings.upsert(
          id,
          uid,
          %{sysmon_metrics_selected: ["network.packets_recv"], metric_groups: [group]},
          scope: scope
        )

      {:ok, stale, html} = live(conn, path)
      assert html =~ "Host packet group"

      put_catalog(id, uid, @error_catalog)

      for selector <- [
            "[phx-click=toggle_metric][phx-value-metric='network.packets_recv']",
            "[phx-click=toggle_metric][phx-value-metric='network.packets_sent']",
            "[phx-click=delete_group]"
          ] do
        assert stale |> element(selector) |> render_click() =~ "Reload the page"
      end

      assert InterfaceData.bulk_update_metrics(scope, id, [uid], false, %{uid => :sysmon}) == 0
      assert InterfaceData.bulk_update_metrics(scope, id, [uid], false, %{}) == 0
      assert InterfaceData.bulk_update_metrics(scope, id, ["ifindex:99"], true, %{"ifindex:99" => :snmp}) == 0

      {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert saved.sysmon_metrics_selected == ["network.packets_recv"]
      assert [%{"id" => "host-group"}] = saved.metric_groups
      assert polled?.()

      {:ok, view, html} = live(conn, path)
      assert html =~ "Select at least one metric to enable collection."
      refute html =~ "Host packet group"
      refute html =~ "network.packets_recv"

      view |> element("[phx-click=toggle_favorite]") |> render_click()
      view |> element("[phx-click=open_group_modal]") |> render_click()

      view
      |> element("#chart-group-form")
      |> render_submit(%{"group" => %{"id" => "", "name" => "Port errors", "metrics" => %{"ifInErrors" => "true"}}})

      assert render(view) =~ "Port errors"
      assert polled?.()

      view |> element("button[phx-click=toggle_metric][phx-value-metric=ifInErrors]") |> render_click()
      {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert saved.favorited
      assert saved.metrics_selected == ["ifInErrors"]
      assert saved.sysmon_metrics_selected == ["network.packets_recv"]
      assert polled?.()
    end

    test "agent edits after a catalog is lost keep SNMP settings, rules and groups", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:56"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      polled? = polled_host_port(id, uid, 56)
      put_catalog(id, uid, @error_catalog)

      threshold = %{"enabled" => true, "comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}

      groups = [
        %{"id" => "octets", "name" => "Port octets", "metrics" => ["ifInOctets", "ifHCOutOctets"]},
        %{"id" => "errors", "name" => "Port errors", "metrics" => ["ifInErrors"]}
      ]

      {:ok, before} =
        InterfaceSettings.upsert(
          id,
          uid,
          %{
            metrics_enabled: true,
            metrics_selected: ["ifInErrors"],
            metric_thresholds: %{"ifInErrors" => threshold},
            metric_groups: groups
          },
          scope: scope
        )

      rules_enabled? = fn ->
        %{rows: rows} =
          Repo.query!(
            """
            SELECT 'event', enabled FROM platform.event_rules WHERE name = $1
            UNION ALL
            SELECT 'alert', enabled FROM platform.stateful_alert_rules WHERE name = $2
            """,
            ["metric:event:#{id}:#{uid}:ifInErrors", "metric:alert:#{id}:#{uid}:ifInErrors"]
          )

        Enum.sort(rows) == [["alert", true], ["event", true]]
      end

      unchanged? = fn ->
        {:ok, now} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        keys = [:metrics_enabled, :metrics_selected, :metric_thresholds]
        Map.take(now, keys) == Map.take(before, keys) and Enum.take(now.metric_groups, 2) == groups
      end

      assert is_nil(before.sysmon_metrics_selected)
      assert rules_enabled?.()
      assert polled?.()
      put_catalog(id, uid, [])

      {:ok, view, html} = live(conn, path)
      refute html =~ "Port octets"
      refute html =~ "Port errors"

      assert render_click(view, "delete_group", %{"group_id" => "octets"}) =~ "Failed to delete"
      render_click(view, "open_group_modal", %{"group_id" => "octets"})
      refute has_element?(view, "#chart-group-form input[value='Port octets']")

      foreign = %{"id" => "octets", "name" => "Taken", "metrics" => %{"network.packets_recv" => "true"}}
      assert render_submit(view, "save_group", %{"group" => foreign}) =~ "Failed to save"
      assert unchanged?.()

      new_group = %{"id" => "", "name" => "Packet rates", "metrics" => %{"network.packets_recv" => "true"}}
      assert render_submit(view, "save_group", %{"group" => new_group}) =~ "Packet rates"

      toggle = "button[phx-click=toggle_metric][phx-value-metric='network.packets_recv']"
      assert has_element?(view, toggle <> "[aria-pressed=true]")
      view |> element(toggle) |> render_click()

      {:ok, hidden} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert hidden.sysmon_metrics_selected == []
      assert hidden.metric_groups == groups
      {:ok, reloaded, _html} = live(conn, path)
      assert has_element?(reloaded, toggle <> "[aria-pressed=false]")

      assert InterfaceData.bulk_update_metrics(scope, id, [uid], true, %{uid => :sysmon}) == 1
      assert InterfaceData.bulk_update_metrics(scope, id, [uid], false, %{uid => :sysmon}) == 1
      assert unchanged?.()
      assert rules_enabled?.()
      assert polled?.()

      put_catalog(id, uid, @error_catalog)
      {:ok, _view, html} = live(conn, path)
      assert html =~ "Port octets"
      assert html =~ "Port errors"
      refute html =~ "Select at least one metric to enable collection."
      assert unchanged?.()
      assert rules_enabled?.()
      assert polled?.()
    end

    test "a disabled generated alert survives chart edits and follows real threshold and polling edits", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:59"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      _polled? = polled_host_port(id, uid, 59)
      put_catalog(id, uid, @error_catalog)

      threshold = %{"enabled" => true, "comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}
      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}
      attrs = Map.put(on, :metric_thresholds, %{"ifInErrors" => threshold})
      {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)

      alert = "metric:alert:#{id}:#{uid}:ifInErrors"

      alert_enabled? = fn ->
        %{rows: [[enabled]]} =
          Repo.query!("SELECT enabled FROM platform.stateful_alert_rules WHERE name = $1", [alert])

        enabled
      end

      disable_alert = fn ->
        Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [alert])
      end

      assert alert_enabled?.()
      disable_alert.()
      put_catalog(id, uid, [])

      {:ok, view, _html} = live(conn, path)
      view |> element("button[phx-click=toggle_metric][phx-value-metric='network.packets_recv']") |> render_click()
      refute alert_enabled?.()

      group = %{"id" => "", "name" => "Packet rates", "metrics" => %{"network.packets_recv" => "true"}}
      assert render_submit(view, "save_group", %{"group" => group}) =~ "Packet rates"
      refute alert_enabled?.()
      view |> element("[phx-click=delete_group]") |> render_click()
      refute alert_enabled?.()

      assert InterfaceData.bulk_update_metrics(scope, id, [uid], false, %{uid => :sysmon}) == 1
      refute alert_enabled?.()
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{favorited: true}, scope: scope)
      refute alert_enabled?.()

      put_catalog(id, uid, @error_catalog)
      raised = %{metric_thresholds: %{"ifInErrors" => %{threshold | "value" => 9}}}
      {:ok, _} = InterfaceSettings.upsert(id, uid, raised, scope: scope)
      assert alert_enabled?.()

      {:ok, _} = InterfaceSettings.upsert(id, uid, %{metrics_enabled: false, metrics_selected: []}, scope: scope)
      refute alert_enabled?.()
      {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
      assert alert_enabled?.()
    end

    test "a stale page keeps the other source's newer chart groups", %{conn: conn, scope: scope, device_uid: id} do
      use_interface_rates()
      uid = "ifindex:60"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      _polled? = polled_host_port(id, uid, 60)

      names = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings.metric_groups |> Enum.map(& &1["name"]) |> Enum.sort()
      end

      save = fn view, name, metric ->
        group = %{"id" => "", "name" => name, "metrics" => %{metric => "true"}}
        assert render_submit(view, "save_group", %{"group" => group}) =~ "Chart group saved"
      end

      delete = fn view -> view |> element("[phx-click=delete_group]") |> render_click() end

      {:ok, host_page, _html} = live(conn, path)
      save.(host_page, "Host one", "network.packets_recv")

      put_catalog(id, uid, @error_catalog)
      {:ok, snmp_page, _html} = live(conn, path)
      save.(snmp_page, "Port one", "ifInErrors")

      put_catalog(id, uid, [])
      delete.(host_page)
      assert names.() == ["Port one"]
      save.(host_page, "Host two", "network.packets_sent")
      assert names.() == ["Host two", "Port one"]

      put_catalog(id, uid, @error_catalog)
      delete.(snmp_page)
      assert names.() == ["Host two"]
      save.(snmp_page, "Port two", "ifInErrors")
      assert names.() == ["Host two", "Port two"]
    end

    test "rejected first toggles show as off again while saved ones stay on", %{scope: scope, device_uid: id} do
      [rejected, saved] = uids = ["ifindex:61", "ifindex:62"]

      rows =
        for {uid, index} <- Enum.zip(uids, 61..62) do
          Repo.insert_all("discovered_interfaces", [
            %{
              timestamp: ~U[2100-02-01 00:00:00Z],
              device_id: id,
              interface_uid: uid,
              if_index: index,
              if_name: "testport#{index}",
              metadata: %{"source" => "sysmon"}
            }
          ])

          %{
            "interface_uid" => uid,
            "if_index" => index,
            "metadata" => %{"source" => "sysmon"},
            "metrics_enabled" => false
          }
        end

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: scope,
          device_uid: id,
          favorited_interfaces: MapSet.new(),
          metrics_enabled_interfaces: MapSet.new(),
          network_interfaces: rows
        }
      }

      flush = fn toggled ->
        toggled = Enum.reduce(toggled, socket, &InterfaceRuntime.toggle_metrics(&2, &1, InterfaceRates))
        assert Enum.any?(toggled.assigns.network_interfaces, & &1["metrics_enabled"])
        token = toggled.assigns.interface_metrics_flush_token
        flushed = InterfaceRuntime.flush_interface_metrics(toggled, token, InterfaceRates)
        shown = for row <- flushed.assigns.network_interfaces, row["metrics_enabled"], do: row["interface_uid"]
        assert flushed.assigns.metrics_enabled_interfaces == MapSet.new(shown)
        shown
      end

      put_catalog(id, rejected, @error_catalog)
      assert flush.([rejected]) == []
      assert flush.([rejected, saved]) == [saved]
    end

    test "a catalog discovered during the save delay or an open bulk edit does not stop polling", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:57"
      polled? = polled_host_port(id, uid, 57)
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{sysmon_metrics_selected: ["network.bytes_recv"]}, scope: scope)

      shown = %{"interface_uid" => uid, "if_index" => 57, "metadata" => %{"source" => "sysmon"}}
      discovered = Map.put(shown, "available_metrics", @error_catalog)

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: scope,
          device_uid: id,
          favorited_interfaces: MapSet.new(),
          selected_interfaces: MapSet.new([uid]),
          metrics_enabled_interfaces: MapSet.new([uid]),
          network_interfaces: [shown]
        }
      }

      toggled = InterfaceRuntime.toggle_metrics(socket, uid, InterfaceRates)
      editing = InterfaceRuntime.open_bulk_edit(socket)
      put_catalog(id, uid, @error_catalog)

      refresh = &Phoenix.Component.assign(&1, :network_interfaces, [discovered])
      toggled = refresh.(toggled)
      token = toggled.assigns.interface_metrics_flush_token
      flushed = InterfaceRuntime.flush_interface_metrics(toggled, token, InterfaceRates)
      assert flushed.assigns.flash["error"] =~ "Reload the page"

      applied = InterfaceRuntime.apply_bulk_edit(refresh.(editing), %{"action" => "disable_metrics"}, InterfaceRates)
      assert applied.assigns.flash["info"] =~ "0 interface(s)"

      {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert saved.sysmon_metrics_selected == ["network.bytes_recv"]
      assert polled?.()
    end

    test "the Sysmon selection column is nullable, has no default and starts unset", %{scope: scope, device_uid: id} do
      assert %{rows: [["_text", "YES", nil]]} =
               Repo.query!("""
               SELECT udt_name, is_nullable, column_default FROM information_schema.columns
               WHERE table_schema = 'platform' AND table_name = 'interface_settings'
                 AND column_name = 'sysmon_metrics_selected'
               """)

      {:ok, settings} = InterfaceSettings.upsert(id, "ifindex:58", %{favorited: true}, scope: scope)
      assert is_nil(settings.sysmon_metrics_selected)
    end

    test "a catalog discovered while host charts are being hidden does not stop polling", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:54"
      polled? = polled_host_port(id, uid, 54)
      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
      assert polled?.()

      off = %{
        sysmon: %{sysmon_metrics_selected: []},
        snmp: %{metrics_enabled: false, metrics_selected: []}
      }

      disable = fn source, discover ->
        InterfaceSettings
        |> Ash.Changeset.for_create(
          :upsert,
          Map.merge(off[source], %{device_id: id, interface_uid: uid}),
          scope: scope,
          context: %{metric_source: source}
        )
        |> Ash.Changeset.before_action(fn changeset ->
          discover.()
          changeset
        end)
        |> Ash.create(scope: scope)
      end

      assert {:ok, %{sysmon_metrics_selected: []}} = disable.(:sysmon, fn -> put_catalog(id, uid, @error_catalog) end)
      assert polled?.()

      assert {:error, _} = disable.(:sysmon, fn -> :ok end)
      assert polled?.()

      assert {:ok, _} = disable.(:snmp, fn -> :ok end)
      refute polled?.()
    end

    test "disabling one source keeps the other source's chart groups", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:55"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      polled? = polled_host_port(id, uid, 55)

      group_ids = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings.metric_groups |> Enum.map(& &1["id"]) |> Enum.sort()
      end

      saved = %{
        sysmon: %{
          sysmon_metrics_selected: ["network.packets_recv"],
          metric_groups: [
            %{"id" => "host-group", "name" => "Host packet group", "metrics" => ["network.packets_recv"]}
          ]
        },
        snmp: %{
          metrics_enabled: true,
          metrics_selected: ["ifInErrors"],
          metric_groups: [%{"id" => "snmp-group", "name" => "Port errors", "metrics" => ["ifInErrors"]}]
        }
      }

      catalogs = %{sysmon: [], snmp: @error_catalog}

      save = fn source ->
        put_catalog(id, uid, catalogs[source])
        {:ok, _} = InterfaceSettings.upsert(id, uid, saved[source], scope: scope, context: %{metric_source: source})
      end

      save.(:snmp)
      save.(:sysmon)
      assert group_ids.() == ["host-group", "snmp-group"]
      assert polled?.()

      {:ok, host_page, html} = live(conn, path)
      assert html =~ "Host packet group"
      refute html =~ "Port errors"
      host_page |> element("[phx-click=toggle_metric][phx-value-metric='network.packets_recv']") |> render_click()
      assert group_ids.() == ["snmp-group"]
      assert polled?.()

      save.(:sysmon)
      put_catalog(id, uid, @error_catalog)
      assert group_ids.() == ["host-group", "snmp-group"]
      {:ok, snmp_page, html} = live(conn, path)
      assert html =~ "Port errors"
      refute html =~ "Host packet group"
      snmp_page |> element("button[phx-click=toggle_metric][phx-value-metric=ifInErrors]") |> render_click()
      assert group_ids.() == ["host-group"]
      refute polled?.()

      snmp_page |> element("[phx-click=toggle_favorite]") |> render_click()
      assert group_ids.() == ["host-group"]

      save.(:snmp)
      assert group_ids.() == ["host-group", "snmp-group"]
      assert InterfaceData.bulk_update_metrics(scope, id, [uid], false, %{uid => :snmp}) == 1
      assert group_ids.() == ["host-group"]
    end

    test "only a real SNMP change rewrites a disabled alert or a tuned OID", %{scope: scope, device_uid: id} do
      uid = "ifindex:63"
      _polled? = polled_host_port(id, uid, 63)
      out_errors = %{"name" => "ifOutErrors", "oid" => "1.3.6.1.2.1.2.2.1.20", "data_type" => "counter"}
      put_catalog(id, uid, [out_errors | @error_catalog])

      threshold = %{"enabled" => true, "comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}
      on = &%{metrics_enabled: true, metrics_selected: &1}
      limit = &%{metric_thresholds: %{"ifInErrors" => %{threshold | "value" => &1}}}
      save = fn attrs -> assert {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope) end

      alert = "metric:alert:#{id}:#{uid}:ifInErrors"
      oid = ["ifInErrors::#{uid}", "#{id}.example.test"]
      own_oid = "name = $1 AND snmp_target_id IN (SELECT id FROM platform.snmp_targets WHERE host = $2)"

      state = fn ->
        %{rows: [[enabled]]} =
          Repo.query!("SELECT enabled FROM platform.stateful_alert_rules WHERE name = $1", [alert])

        %{rows: [[scale]]} = Repo.query!("SELECT scale FROM platform.snmp_oid_configs WHERE #{own_oid}", oid)
        {enabled, scale}
      end

      tune = fn ->
        Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [alert])
        Repo.query!("UPDATE platform.snmp_oid_configs SET scale = 8 WHERE #{own_oid}", oid)
        assert state.() == {false, 8.0}
      end

      save.(Map.merge(on.(["ifInErrors", "ifOutErrors"]), limit.(5)))
      assert state.() == {true, 1.0}
      tune.()

      assert InterfaceData.bulk_update_metrics(scope, id, [uid], true, %{uid => :snmp}) == 1
      save.(on.(["ifOutErrors", "ifInErrors"]))
      save.(limit.(5))
      save.(Map.merge(on.(["ifInErrors", "ifOutErrors"]), limit.(5)))
      assert state.() == {false, 8.0}

      assert InterfaceData.bulk_update_tags(scope, id, MapSet.new([uid]), ["edge"]) == 1
      assert InterfaceData.bulk_update_tags(scope, id, MapSet.new([uid]), ["core"]) == 1
      assert InterfaceData.bulk_update_internet_egress(scope, id, MapSet.new([uid]), true) == 1
      group = %{"id" => "errors", "name" => "Errors", "metrics" => ["ifInErrors"]}
      save.(%{metric_groups: [group]})
      save.(%{sysmon_metrics_selected: ["network.packets_recv"]})
      assert {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert %{tags: ["edge", "core"], internet_egress: true, metric_groups: [^group]} = saved
      assert saved.sysmon_metrics_selected == ["network.packets_recv"]
      assert state.() == {false, 8.0}

      save.(limit.(9))
      assert state.() == {true, 8.0}

      tune.()
      save.(on.(["ifInErrors"]))
      assert state.() == {false, 8.0}
    end

    test "a host with two targets rejects SNMP saves until the target is unambiguous", %{scope: scope, device_uid: id} do
      uid = "ifindex:68"
      _polled? = polled_host_port(id, uid, 68)
      put_catalog(id, uid, [@out_errors | @error_catalog])
      on = &%{metrics_enabled: true, metrics_selected: &1}
      off = %{metrics_enabled: false, metrics_selected: []}
      {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)

      Repo.query!(
        """
        INSERT INTO platform.snmp_targets (name, host, port, snmp_profile_id)
        SELECT name || '-alternate', host, 1161, snmp_profile_id FROM platform.snmp_targets WHERE host = $1
        """,
        ["#{id}.example.test"]
      )

      for attrs <- [on.(["ifInErrors", "ifOutErrors"]), on.(["ifInErrors"]), off] do
        assert {:error, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        assert {:ok, %{metrics_selected: ["ifInErrors"]}} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        assert polled_names(id) == ["ifInErrors::#{uid}"]
      end

      Repo.query!("DELETE FROM platform.snmp_targets WHERE host = $1 AND port = 1161", ["#{id}.example.test"])
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
      assert polled_names(id) == []
    end

    test "a threshold saves only with the alert it asks for, and a bad stored one can still be turned off", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:69"
      _polled? = polled_host_port(id, uid, 69)
      put_catalog(id, uid, @error_catalog)

      limit = fn window ->
        alert = %{"enabled" => true, "window_seconds" => window}
        %{metric_thresholds: %{"ifInErrors" => %{"comparison" => "gt", "value" => 5, "alert" => alert}}}
      end

      rule = fn ->
        Repo.query!(
          "SELECT enabled, window_seconds, bucket_seconds FROM platform.stateful_alert_rules WHERE name = $1",
          ["metric:alert:#{id}:#{uid}:ifInErrors"]
        ).rows
      end

      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}

      for window <- [0, "0", "-90", "90s", ""] do
        assert {:error, _} = InterfaceSettings.upsert(id, uid, Map.merge(on, limit.(window)), scope: scope)
      end

      assert {:ok, nil} = InterfaceSettings.get_by_interface(id, uid, scope: scope, not_found_error?: false)
      assert rule.() == []

      for {window, seconds} <- [{"90", 90}, {300, 300}, {90, 90}, {"+120", 120}, {61, 61}] do
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, Map.merge(on, limit.(window)), scope: scope)
        assert [[true, ^seconds, bucket]] = rule.()
        assert bucket in 1..60 and rem(seconds, bucket) == 0
      end

      assert {:error, _} = InterfaceSettings.upsert(id, uid, limit.(0), scope: scope)
      assert [[true, 61, _bucket]] = rule.()

      Repo.update_all(
        from(s in "interface_settings", where: s.device_id == ^id and s.interface_uid == ^uid),
        set: [metric_thresholds: limit.(0).metric_thresholds]
      )

      off = %{metrics_enabled: false, metrics_selected: []}
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
      assert [[false, 61, _bucket]] = rule.()
    end

    test "saving the same selection adds counters discovered later and keeps tuned ones", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:70"
      _polled? = polled_host_port(id, uid, 70)

      [inbound | later] =
        for {name, column} <- [ifInOctets: 10, ifInUcastPkts: 11, ifOutOctets: 16, ifOutUcastPkts: 17] do
          %{"name" => "#{name}", "oid" => "1.3.6.1.2.1.2.2.1.#{column}", "data_type" => "counter"}
        end

      put_catalog(id, uid, [inbound])
      octets = %{metrics_enabled: true, metrics_selected: ["ifInOctets", "ifOutOctets"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, octets, scope: scope)
      assert polled_names(id) == ["ifInOctets::#{uid}"]

      tuned =
        "FROM platform.snmp_oid_configs WHERE snmp_target_id IN (SELECT id FROM platform.snmp_targets WHERE host = $1)"

      Repo.query!("UPDATE platform.snmp_oid_configs SET scale = 8 WHERE id IN (SELECT id #{tuned})", [
        "#{id}.example.test"
      ])

      put_catalog(id, uid, [inbound | later])

      for _ <- 1..2 do
        assert InterfaceData.bulk_update_metrics(scope, id, [uid], true, %{uid => :snmp}) == 1

        assert Repo.query!("SELECT name, scale #{tuned} ORDER BY name", ["#{id}.example.test"]).rows == [
                 ["ifInOctets::#{uid}", 8.0],
                 ["ifInUcastPkts::#{uid}", 1.0],
                 ["ifOutOctets::#{uid}", 1.0],
                 ["ifOutUcastPkts::#{uid}", 1.0]
               ]
      end
    end

    test "a counter upgraded to 64 bits moves its OID and keeps its tuning and alert", %{scope: scope, device_uid: id} do
      columns = [ifInOctets: {10, 6}, ifInUcastPkts: {11, 7}, ifOutOctets: {16, 10}, ifOutUcastPkts: {17, 11}]
      low = "1.3.6.1.2.1.2.2.1"
      high = "1.3.6.1.2.1.31.1.1.1"
      octets = ["ifInOctets", "ifOutOctets"]
      on = &%{metrics_enabled: true, metrics_selected: &1}
      resave = fn uid -> assert InterfaceData.bulk_update_metrics(scope, id, [uid], true, %{uid => :snmp}) == 1 end

      select = fn names ->
        fn uid ->
          opts = [scope: scope, context: %{metric_source: :snmp}]
          assert {:ok, _} = InterfaceSettings.upsert(id, uid, on.(names), opts)
        end
      end

      for {index, save, leftover?} <- [
            {72, resave, false},
            {73, select.(["ifInErrors" | octets]), false},
            {74, resave, true},
            {75, select.(["ifInErrors" | octets]), true}
          ] do
        uid = "ifindex:#{index}"
        host = "#{id}-#{index}.example.test"
        _polled? = polled_host_port(id, uid, index)

        Repo.query!("UPDATE platform.snmp_targets SET host = $1, name = $1 WHERE host = $2", [
          host,
          "#{id}.example.test"
        ])

        Repo.update_all(
          from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid),
          set: [device_ip: host]
        )

        catalog = fn wide? ->
          @error_catalog ++
            for {name, {column, wide}} <- columns do
              %{
                "name" => "#{name}",
                "oid" => "#{low}.#{column}",
                "data_type" => "counter",
                "supports_64bit" => wide?,
                "oid_64bit" => "#{high}.#{wide}"
              }
            end
        end

        alert = %{"enabled" => true}
        limit = %{metric_thresholds: %{"ifInOctets" => %{"comparison" => "gt", "value" => 5, "alert" => alert}}}
        put_catalog(id, uid, catalog.(false))
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, Map.merge(on.(octets), limit), scope: scope)

        target = "(SELECT id FROM platform.snmp_targets WHERE host = $1)"

        Repo.query!("UPDATE platform.snmp_oid_configs SET scale = 8 WHERE snmp_target_id = #{target}", [host])

        Repo.query!(
          "INSERT INTO platform.snmp_oid_configs (oid, name, snmp_target_id) VALUES ('1.3.6.1.2.1.1.3.0', 'uptime', #{target})",
          [host]
        )

        if leftover? do
          Repo.query!(
            "INSERT INTO platform.snmp_oid_configs (oid, name, scale, snmp_target_id) VALUES ($2, $3, 4, #{target})",
            [host, "#{high}.6.#{index}", "ifInOctets::#{uid}"]
          )
        end

        put_catalog(id, uid, catalog.(true))
        save.(uid)

        octet_rows =
          Repo.query!(
            """
            SELECT name, oid, scale FROM platform.snmp_oid_configs
            WHERE snmp_target_id = #{target} AND name NOT LIKE 'ifInErrors::%' ORDER BY name
            """,
            [host]
          ).rows

        assert octet_rows == [
                 if(leftover?,
                   do: ["ifInOctets::#{uid}", "#{high}.6.#{index}", 4.0],
                   else: ["ifInOctets::#{uid}", ".#{high}.6.#{index}", 8.0]
                 ),
                 ["ifInUcastPkts::#{uid}", ".#{high}.7.#{index}", 8.0],
                 ["ifOutOctets::#{uid}", ".#{high}.10.#{index}", 8.0],
                 ["ifOutUcastPkts::#{uid}", ".#{high}.11.#{index}", 8.0],
                 ["uptime", "1.3.6.1.2.1.1.3.0", 1.0]
               ]

        rule = "metric:alert:#{id}:#{uid}:ifInOctets"
        sql = "SELECT enabled FROM platform.stateful_alert_rules WHERE name = $1"
        assert Repo.query!(sql, [rule]).rows == [[true]]
      end
    end

    test "saves match stored OIDs in either spelling without duplicating or retuning them", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:85"
      _polled? = polled_host_port(id, uid, 85)
      dotted = for metric <- [@out_errors | @error_catalog], do: Map.update!(metric, "oid", &("." <> &1))
      put_catalog(id, uid, dotted)

      rows =
        "FROM platform.snmp_oid_configs WHERE snmp_target_id = (SELECT id FROM platform.snmp_targets WHERE host = $1)"

      host = ["#{id}.example.test"]
      Repo.query!("UPDATE platform.snmp_oid_configs SET scale = 8 WHERE id IN (SELECT id #{rows})", host)

      Repo.query!(
        """
        INSERT INTO platform.snmp_oid_configs (oid, name, scale, snmp_target_id)
        SELECT '1.3.6.1.2.1.1.3.0', 'uptime', 3, snmp_target_id #{rows}
        """,
        host
      )

      stored = fn -> Repo.query!("SELECT name, oid, scale #{rows} ORDER BY name", host).rows end
      inbound = ["ifInErrors::#{uid}", "1.3.6.1.2.1.2.2.1.14.85", 8.0]
      outbound = ["ifOutErrors::#{uid}", ".1.3.6.1.2.1.2.2.1.20.85", 1.0]
      uptime = ["uptime", "1.3.6.1.2.1.1.3.0", 3.0]

      for {names, expected} <- [
            {["ifInErrors"], [inbound, uptime]},
            {["ifInErrors"], [inbound, uptime]},
            {["ifInErrors", "ifOutErrors"], [inbound, outbound, uptime]},
            {[], [uptime]}
          ] do
        attrs = %{metrics_enabled: names != [], metrics_selected: names}
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        assert stored.() == expected
      end
    end

    test "conflicting spellings of one counter reject the save and equivalent ones stay", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:86"
      _polled? = polled_host_port(id, uid, 86)
      put_catalog(id, uid, [@out_errors | @error_catalog])

      rows =
        "FROM platform.snmp_oid_configs WHERE snmp_target_id = (SELECT id FROM platform.snmp_targets WHERE host = $1)"

      host = ["#{id}.example.test"]

      Repo.query!(
        "INSERT INTO platform.snmp_oid_configs (oid, name, snmp_target_id) SELECT '.' || oid, name, snmp_target_id #{rows}",
        host
      )

      stored = fn -> Repo.query!("SELECT id, name, oid, scale #{rows} ORDER BY id", host).rows end
      equivalent = stored.()
      on = &%{metrics_enabled: true, metrics_selected: &1}

      assert {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)
      assert length(equivalent) == 2
      assert stored.() == equivalent

      Repo.query!(
        "UPDATE platform.snmp_oid_configs SET scale = 8 WHERE id IN (SELECT id #{rows} AND oid LIKE '.%')",
        host
      )

      conflicting = stored.()

      for names <- [["ifInErrors"], ["ifInErrors", "ifOutErrors"]] do
        assert {:error, error} = InterfaceSettings.upsert(id, uid, on.(names), scope: scope)
        assert Exception.message(error) =~ "conflicting definitions"
        assert stored.() == conflicting
      end

      {:ok, page, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
      html = page |> element("button[phx-click=toggle_metric][phx-value-metric=ifOutErrors]") |> render_click()
      assert html =~ "conflicting definitions"
      assert stored.() == conflicting

      put_catalog(id, uid, [%{hd(@error_catalog) | "oid" => "1.3.6.1.2.1.2.2.1.15"}])
      assert {:error, error} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)
      assert Exception.message(error) =~ "conflicting definitions"
      assert stored.() == conflicting
      put_catalog(id, uid, [@out_errors | @error_catalog])

      retune =
        &Repo.query!(
          "UPDATE platform.snmp_oid_configs SET scale = #{&1} WHERE id IN (SELECT id #{rows} AND oid LIKE '.%.14.86')",
          host
        )

      retune.(1)
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors", "ifOutErrors"]), scope: scope)
      retune.(8)
      put_catalog(id, uid, [@out_errors])
      retained = stored.()
      assert length(retained) == 3

      assert {:error, error} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)
      assert Exception.message(error) =~ "conflicting definitions"
      assert stored.() == retained

      Repo.update_all(
        from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid),
        set: [available_metrics: [], metadata: %{}]
      )

      assert {:error, error} =
               InterfaceSettings.upsert(id, uid, on.(["ifInErrors", "ifOutErrors"]), scope: scope)

      assert Exception.message(error) =~ "conflicting definitions"
      assert stored.() == retained

      assert {:ok, %{favorited: true}} = InterfaceSettings.upsert(id, uid, %{favorited: true}, scope: scope)
      assert stored.() == retained

      put_catalog(id, uid, [@out_errors])
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifOutErrors"]), scope: scope)
      assert [[_id, out_name, _oid, _scale]] = stored.()
      assert out_name == "ifOutErrors::#{uid}"

      for {oid, scale} <- [{"1.3.6.1.2.1.2.2.1.14.86", 1}, {".1.3.6.1.2.1.2.2.1.14.86", 8}] do
        Repo.query!(
          """
          INSERT INTO platform.snmp_oid_configs (oid, name, scale, snmp_target_id)
          SELECT '#{oid}', $2, #{scale}, id FROM platform.snmp_targets WHERE host = $1
          """,
          host ++ ["ifInErrors::#{uid}"]
        )
      end

      stale = stored.()
      assert {:error, error} = InterfaceSettings.upsert(id, uid, on.(["ifOutErrors"]), scope: scope)
      assert Exception.message(error) =~ "conflicting definitions"
      assert stored.() == stale

      off = %{metrics_enabled: false, metrics_selected: []}
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
      assert stored.() == []
    end

    test "deselecting a counter that conflicts with a kept or moved one rejects the save", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:88"
      _polled? = polled_host_port(id, uid, 88)
      put_catalog(id, uid, [@out_errors | @error_catalog])
      on = &%{metrics_enabled: true, metrics_selected: &1}
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors", "ifOutErrors"]), scope: scope)

      rows =
        "FROM platform.snmp_oid_configs WHERE snmp_target_id = (SELECT id FROM platform.snmp_targets WHERE host = $1)"

      host = ["#{id}.example.test"]

      Repo.query!(
        "UPDATE platform.snmp_oid_configs SET oid = '.1.3.6.1.2.1.2.2.1.14.88', scale = 8 WHERE id IN (SELECT id #{rows} AND name LIKE 'ifOutErrors::%')",
        host
      )

      stored = fn -> Repo.query!("SELECT id, name, oid, scale #{rows} ORDER BY id", host).rows end
      conflicting = stored.()
      assert length(conflicting) == 2

      settled = [@out_errors | @error_catalog]
      moved = [@out_errors, %{hd(@error_catalog) | "oid" => "1.3.6.1.2.1.2.2.1.15"}]
      undiscovered = [@out_errors]

      for catalog <- [settled, moved, undiscovered] do
        put_catalog(id, uid, catalog)
        assert {:error, error} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)
        assert Exception.message(error) =~ "conflicting definitions"
        assert stored.() == conflicting

        assert {:ok, %{metrics_selected: ["ifInErrors", "ifOutErrors"]}} =
                 InterfaceSettings.get_by_interface(id, uid, scope: scope)
      end
    end

    test "a custom counter on the same OID rejects the save and keeps everything as it was", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      host = "#{id}.example.test"
      high = "1.3.6.1.2.1.31.1.1.1.6"

      octets = fn wide? ->
        %{
          "name" => "ifInOctets",
          "oid" => "1.3.6.1.2.1.2.2.1.10",
          "data_type" => "counter",
          "supports_64bit" => wide?,
          "oid_64bit" => high
        }
      end

      for {index, metric, earlier, later, taken} <- [
            {78, "ifOutErrors", [], [@out_errors], "." <> @out_errors["oid"]},
            {79, "ifInOctets", [octets.(false)], [octets.(true)], high},
            {87, "ifInOctets", [octets.(false)], [octets.(true)], octets.(false)["oid"]}
          ] do
        uid = "ifindex:#{index}"
        _polled? = polled_host_port(id, uid, index)
        both = %{metrics_enabled: true, metrics_selected: ["ifInErrors", metric]}
        threshold = %{"comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}
        put_catalog(id, uid, earlier ++ @error_catalog)

        attrs = Map.put(both, :metric_thresholds, %{"ifInErrors" => threshold})
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)

        target = "(SELECT id FROM platform.snmp_targets WHERE host = $1)"
        alert = "metric:alert:#{id}:#{uid}:ifInErrors"
        Repo.query!("UPDATE platform.snmp_oid_configs SET scale = 8 WHERE snmp_target_id = #{target}", [host])
        Repo.query!("UPDATE platform.snmp_targets SET name = 'Core Router 1' WHERE host = $1", [host])
        Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [alert])

        Repo.query!(
          "INSERT INTO platform.snmp_oid_configs (oid, name, scale, snmp_target_id) VALUES ($2, 'Uplink counter', 3, #{target})",
          [host, "#{taken}.#{index}"]
        )

        state = fn ->
          %{rows: oids} =
            Repo.query!(
              """
              SELECT t.name, o.id, o.oid, o.name, o.scale FROM platform.snmp_oid_configs o
              JOIN platform.snmp_targets t ON t.id = o.snmp_target_id WHERE t.host = $1 ORDER BY o.id
              """,
              [host]
            )

          %{rows: rules} = Repo.query!("SELECT enabled FROM platform.stateful_alert_rules WHERE name = $1", [alert])
          {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
          {oids, rules, settings.metrics_selected}
        end

        put_catalog(id, uid, later ++ @error_catalog)
        before = state.()
        assert {_oids, [[false]], ["ifInErrors", ^metric]} = before

        assert {:error, error} = InterfaceSettings.upsert(id, uid, both, scope: scope)
        assert Exception.message(error) =~ "Uplink counter"
        assert state.() == before

        {:ok, page, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        html = page |> element("button[phx-click=toggle_metric][phx-value-metric=ifInErrors]") |> render_click()
        assert html =~ "Uplink counter"
        assert html =~ "Core Router 1"
        assert state.() == before

        off = %{metrics_enabled: false, metrics_selected: []}
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
        assert {[["Core Router 1", _id, _oid, "Uplink counter", 3.0]], [[false]], []} = state.()
        Repo.query!("DELETE FROM platform.snmp_targets WHERE host = $1", [host])
      end
    end

    test "discovery that drops the catalog or port during a disable does not leave it polled", %{
      scope: scope,
      device_uid: id
    } do
      port = fn uid ->
        from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid)
      end

      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}

      for {index, discover} <- [
            {76, fn uid -> put_catalog(id, uid, []) end},
            {77, fn uid -> Repo.delete_all(port.(uid)) end}
          ] do
        uid = "ifindex:#{index}"
        _polled? = polled_host_port(id, uid, index)
        put_catalog(id, uid, @error_catalog)
        {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
        assert polled_names(id) == ["ifInErrors::#{uid}"]

        assert {:ok, %{metrics_enabled: false}} =
                 InterfaceSettings
                 |> Ash.Changeset.for_create(
                   :upsert,
                   %{device_id: id, interface_uid: uid, metrics_enabled: false, metrics_selected: []},
                   scope: scope,
                   context: %{metric_source: :snmp}
                 )
                 |> Ash.Changeset.before_action(fn changeset ->
                   discover.(uid)
                   changeset
                 end)
                 |> Ash.create(scope: scope)

        assert polled_names(id) == []
        Repo.query!("DELETE FROM platform.snmp_targets WHERE host = $1", ["#{id}.example.test"])
      end
    end

    test "losing an ordinary port's catalog rejects a stale choice but not turning collection off", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:71"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      _polled? = polled_host_port(id, uid, 71)

      Repo.update_all(
        from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid),
        set: [metadata: %{}]
      )

      put_catalog(id, uid, [@out_errors | @error_catalog])
      both = %{metrics_enabled: true, metrics_selected: ["ifInErrors", "ifOutErrors"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, both, scope: scope)
      {:ok, stale, _html} = live(conn, path)
      deselect = "button[phx-click=toggle_metric][phx-value-metric=ifInErrors]"

      put_catalog(id, uid, [])
      assert stale |> element(deselect) |> render_click() =~ "Reload the page"
      {:ok, kept} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert kept.metrics_selected == ["ifInErrors", "ifOutErrors"]
      assert polled_names(id) == ["ifInErrors::#{uid}", "ifOutErrors::#{uid}"]

      put_catalog(id, uid, @error_catalog)
      {:ok, partial, _html} = live(conn, path)
      partial |> element(deselect) |> render_click()
      {:ok, kept} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert kept.metrics_selected == ["ifOutErrors"]
      assert polled_names(id) == ["ifOutErrors::#{uid}"]

      put_catalog(id, uid, [])
      assert InterfaceData.bulk_update_metrics(scope, id, [uid], false, %{uid => :snmp}) == 1
      assert polled_names(id) == []
    end

    test "a failed polling or rule write rejects the save and the same save works after recovery", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:66"
      _polled? = polled_host_port(id, uid, 66)
      out_errors = %{"name" => "ifOutErrors", "oid" => "1.3.6.1.2.1.2.2.1.20", "data_type" => "counter"}
      put_catalog(id, uid, [out_errors | @error_catalog])

      threshold = %{"enabled" => true, "comparison" => "gt", "value" => 5}
      targets = "SELECT id FROM platform.snmp_targets WHERE host = '#{id}.example.test'"
      oids = "SELECT id FROM platform.snmp_oid_configs WHERE snmp_target_id IN (#{targets})"

      block_name = fn table, name ->
        [
          "ALTER TABLE platform.#{table} ADD CONSTRAINT synthetic_block CHECK (name <> '#{name}') NOT VALID",
          "ALTER TABLE platform.#{table} DROP CONSTRAINT synthetic_block"
        ]
      end

      hold = fn table, ids ->
        [
          "CREATE TABLE platform.synthetic_hold (id uuid REFERENCES platform.#{table} (id))",
          "INSERT INTO platform.synthetic_hold #{ids}",
          "DROP TABLE platform.synthetic_hold"
        ]
      end

      polled = fn ->
        Repo.query!("SELECT name FROM platform.snmp_oid_configs WHERE id IN (#{oids}) ORDER BY name").rows
      end

      names = fn metrics -> for metric <- metrics, do: ["#{metric}::#{uid}"] end

      fails_then_saves = fn attrs, expected, failure ->
        {broken, [recover]} = Enum.split(failure, -1)
        {:ok, before} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        polled_before = polled.()

        Enum.each(broken, &Repo.query!/1)
        assert {:error, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        {:ok, kept} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        fields = [:metrics_enabled, :metrics_selected, :metric_thresholds]
        assert Map.take(kept, fields) == Map.take(before, fields)
        assert polled.() == polled_before

        Repo.query!(recover)
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        assert polled.() == names.(expected)
      end

      on = &%{metrics_enabled: true, metrics_selected: &1}
      off = %{metrics_enabled: false, metrics_selected: []}
      both = ["ifInErrors", "ifOutErrors"]
      {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)

      fails_then_saves.(on.(both), both, block_name.("snmp_oid_configs", "ifOutErrors::#{uid}"))

      fails_then_saves.(
        %{metric_thresholds: %{"ifInErrors" => threshold}},
        both,
        block_name.("event_rules", "metric:event:#{id}:#{uid}:ifInErrors")
      )

      fails_then_saves.(on.(["ifInErrors"]), ["ifInErrors"], hold.("snmp_oid_configs", oids))
      fails_then_saves.(off, [], hold.("snmp_oid_configs", oids))
    end

    test "a page that could not read its settings rejects edits until they load", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:67"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      _polled? = polled_host_port(id, uid, 67)
      stored_group = %{"id" => "packets", "name" => "Packets in", "metrics" => ["network.packets_recv"]}

      {:ok, _} =
        InterfaceSettings.upsert(
          id,
          uid,
          %{favorited: true, sysmon_metrics_selected: ["network.packets_recv"], metric_groups: [stored_group]},
          scope: scope
        )

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        Map.take(settings, [:favorited, :sysmon_metrics_selected, :metric_groups, :internet_egress])
      end

      before = stored.()
      rename = &"ALTER TABLE platform.interface_settings RENAME COLUMN #{&1} TO #{&2}"
      Repo.query!(rename.("sysmon_metrics_selected", "synthetic_unreadable"))
      {:ok, view, html} = live(conn, path)
      Repo.query!(rename.("synthetic_unreadable", "sysmon_metrics_selected"))
      assert html =~ "Interface settings could not be loaded"

      group = %{"id" => "", "name" => "Bytes in", "metrics" => %{"network.bytes_recv" => "true"}}
      toggle = %{"metric" => "network.bytes_recv"}

      for {event, params} <- [
            {"toggle_metric", toggle},
            {"toggle_favorite", %{}},
            {"save_group", %{"group" => group}},
            {"delete_group", %{"group_id" => "packets"}},
            {"save_egress_settings", %{"egress" => %{"internet_egress" => "true"}}}
          ] do
        assert render_click(view, event, params) =~ "Interface settings could not be loaded"
        assert stored.() == before
      end

      {:ok, view, html} = live(conn, path)
      refute html =~ "Interface settings could not be loaded"
      render_click(view, "toggle_metric", toggle)
      assert stored.().sysmon_metrics_selected == ["network.bytes_recv", "network.packets_recv"]
      assert stored.().metric_groups == [stored_group]
    end

    test "the device table enables the counters a port offers and reports a port that offers none", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:92"
      _polled? = polled_host_port(id, uid, 92)

      wide =
        for {name, column} <- [ifHCInOctets: 6, ifHCOutOctets: 10] do
          %{"name" => "#{name}", "oid" => "1.3.6.1.2.1.31.1.1.1.#{column}", "data_type" => "counter"}
        end

      socket = fn catalog ->
        row = %{"interface_uid" => uid, "if_index" => 92, "available_metrics" => catalog, "metrics_enabled" => false}

        %Socket{
          assigns: %{
            __changed__: %{},
            flash: %{},
            current_scope: scope,
            device_uid: id,
            favorited_interfaces: MapSet.new([uid]),
            selected_interfaces: MapSet.new([uid]),
            metrics_enabled_interfaces: MapSet.new(),
            network_interfaces: [row]
          }
        }
      end

      toggle = fn socket ->
        toggled = InterfaceRuntime.toggle_metrics(socket, uid, InterfaceRates)
        InterfaceRuntime.flush_interface_metrics(toggled, toggled.assigns.interface_metrics_flush_token, InterfaceRates)
      end

      bulk = fn socket ->
        socket
        |> InterfaceRuntime.open_bulk_edit()
        |> InterfaceRuntime.apply_bulk_edit(%{"action" => "enable_metrics"}, InterfaceRates)
      end

      favorites = &InterfaceRuntime.enable_favorited_metrics(&1, InterfaceRates)
      polled = fn names -> for name <- Enum.sort(names), do: "#{name}::#{uid}" end
      off = %{metrics_enabled: false, metrics_selected: []}

      for enable <- [toggle, bulk, favorites],
          {catalog, expected} <- [
            {@error_catalog, ["ifInErrors"]},
            {[@out_errors | @octet_catalog], ["ifInOctets"]},
            {@error_catalog ++ wide, ["ifHCInOctets", "ifHCOutOctets"]}
          ] do
        put_catalog(id, uid, catalog)
        enabled = enable.(socket.(catalog))
        assert enabled.assigns.metrics_enabled_interfaces == MapSet.new([uid])
        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        assert Enum.sort(saved.metrics_selected) == expected
        assert polled_names(id) == polled.(expected)
        {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
      end

      for enable <- [toggle, bulk, favorites] do
        put_catalog(id, uid, [%{"name" => "ifInErrors"}])
        assert enable.(socket.(@error_catalog)).assigns.metrics_enabled_interfaces == MapSet.new()
        assert {:ok, %{metrics_enabled: false}} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      end

      put_catalog(id, uid, [@out_errors | @error_catalog])
      both = %{metrics_enabled: true, metrics_selected: ["ifInErrors", "ifOutErrors"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, both, scope: scope)

      for enable <- [toggle, bulk, favorites], catalog <- [@error_catalog, @octet_catalog] do
        put_catalog(id, uid, catalog)
        assert enable.(socket.(catalog)).assigns.metrics_enabled_interfaces == MapSet.new([uid])
        {:ok, kept} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        assert kept.metrics_selected == both.metrics_selected
        assert polled_names(id) == polled.(both.metrics_selected)
      end
    end

    test "every writer rejects a new selection that cannot be polled and leaves stored polling alone", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:93"
      polled? = polled_host_port(id, uid, 93)
      put_catalog(id, uid, [@out_errors])
      octets = %{metrics_enabled: true, metrics_selected: ["ifInOctets", "ifOutOctets"]}

      assert {:error, error} = InterfaceSettings.upsert(id, uid, octets, scope: scope)
      assert Exception.message(error) =~ "None of the selected counters can be polled"
      assert {:ok, nil} = InterfaceSettings.get_by_interface(id, uid, scope: scope, not_found_error?: false)
      assert {:error, _} = InterfaceSettings.upsert(id, "ifindex:94", octets, scope: scope)
      assert polled?.()

      {:ok, stored} = InterfaceSettings.upsert(id, uid, %{favorited: true}, scope: scope)
      update = fn attrs -> stored |> Ash.Changeset.for_update(:update, attrs, scope: scope) |> Ash.update() end
      assert {:error, _} = update.(octets)
      assert {:ok, %{metrics_enabled: false}} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert polled?.()
      assert {:ok, %{metrics_selected: ["ifOutErrors"]}} = update.(%{metrics_enabled: true})

      partial = %{metrics_enabled: true, metrics_selected: ["ifInOctets", "ifOutErrors"]}
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, partial, scope: scope)
      assert polled_names(id) == ["ifOutErrors::#{uid}"]
    end

    test "create, PATCH and the enable action sync polling and rules like a page save", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      patch = fn settings, attrs -> user |> patch_settings(settings, attrs) |> json_response(200) end

      action = fn settings, attrs ->
        {:ok, _} =
          settings
          |> Ash.Changeset.for_update(:set_metrics_enabled, %{enabled: attrs["metrics_enabled"]}, scope: scope)
          |> Ash.update()
      end

      uid = "ifindex:98"
      _polled? = polled_host_port(id, uid, 98)
      put_catalog(id, uid, @error_catalog)
      sibling = "#{id}-sibling"
      poll_counter(sibling, uid, "ifInErrors", 98)
      drop_polled_errors(id, uid)
      threshold = %{"comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}

      rules = fn ->
        for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
          name = "metric:#{kind}:#{id}:#{uid}:ifInErrors"
          %{rows: [[enabled]]} = Repo.query!("SELECT enabled FROM platform.#{table} WHERE name = $1", [name])
          enabled
        end
      end

      current = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings
      end

      attrs = %{
        device_id: id,
        interface_uid: uid,
        metrics_enabled: true,
        metrics_selected: ["ifInErrors"],
        metric_thresholds: %{"ifInErrors" => threshold}
      }

      {:ok, _} = InterfaceSettings |> Ash.Changeset.for_create(:create, attrs, scope: scope) |> Ash.create()
      polled = ["ifInErrors::#{uid}"]
      assert {polled_names(id), rules.()} == {polled, [true, true]}

      for save <- [patch, action] do
        save.(current.(), %{"metrics_enabled" => false})
        assert current.().metrics_selected == []
        assert {polled_names(id), rules.()} == {[], [false, false]}

        save.(current.(), %{"metrics_enabled" => true})
        assert current.().metrics_selected == ["ifInErrors"]
        assert {polled_names(id), rules.()} == {polled, [true, true]}
      end

      Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [
        "metric:alert:#{id}:#{uid}:ifInErrors"
      ])

      for unchanged <- [
            %{"metrics_selected" => ["ifInErrors"]},
            %{"tags" => ["edge"]},
            %{"sysmon_metrics_selected" => ["network.packets_recv"]},
            %{"sysmon_metrics_selected" => []}
          ] do
        patch.(current.(), unchanged)
        assert {polled_names(id), rules.()} == {polled, [true, false]}
      end

      patch.(current.(), %{"metric_thresholds" => %{"ifInErrors" => %{threshold | "value" => 9}}})
      assert rules.() == [true, true]
      assert polled_names(sibling) == ["ifInErrors::#{uid}"]
    end

    test "removing a threshold or its alert disables only the rules it generated", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      uid = "ifindex:100"
      _polled? = polled_host_port(id, uid, 100)
      put_catalog(id, uid, [@out_errors | @error_catalog])
      limit = %{"comparison" => "gt", "value" => 5}
      alerting = Map.put(limit, "alert", %{"enabled" => true})
      percentage = Map.put(alerting, "threshold_type", "percentage")

      rules = fn counter ->
        for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
          name = "metric:#{kind}:#{id}:#{uid}:#{counter}"
          %{rows: [[enabled]]} = Repo.query!("SELECT enabled FROM platform.#{table} WHERE name = $1", [name])
          enabled
        end
      end

      patch = fn thresholds ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        user |> patch_settings(settings, %{"metric_thresholds" => thresholds}) |> json_response(200)
      end

      upsert = fn thresholds ->
        {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_thresholds: thresholds}, scope: scope)
      end

      for save <- [patch, upsert],
          {thresholds, inbound, outbound} <- [
            {%{"ifInErrors" => limit, "ifOutErrors" => percentage}, [true, false], [true, false]},
            {%{"ifOutErrors" => percentage}, [false, false], [true, false]},
            {%{}, [false, false], [false, false]}
          ] do
        initial = %{"ifInErrors" => alerting, "ifOutErrors" => alerting}
        on = %{metrics_enabled: true, metrics_selected: ["ifInErrors", "ifOutErrors"], metric_thresholds: initial}
        {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
        assert {rules.("ifInErrors"), rules.("ifOutErrors")} == {[true, true], [true, true]}

        Repo.update_all(
          from(s in "interface_settings", where: s.device_id == ^id and s.interface_uid == ^uid),
          set: [metric_thresholds: %{initial | "ifOutErrors" => percentage}]
        )

        Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [
          "metric:alert:#{id}:#{uid}:ifOutErrors"
        ])

        save.(thresholds)
        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        assert saved.metric_thresholds == thresholds
        assert {rules.("ifInErrors"), rules.("ifOutErrors")} == {inbound, outbound}
      end
    end

    test "saving the same selection through any action polls what discovery added since, unlike a chart edit", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      uid = "ifindex:102"
      _polled? = polled_host_port(id, uid, 102)
      selection = ["ifInOctets", "ifOutErrors"]
      on = %{metrics_enabled: true, metrics_selected: selection}
      out_errors = ["ifOutErrors::#{uid}", ".1.3.6.1.2.1.2.2.1.20.102"]

      wide = [
        @out_errors
        | Enum.map(@octet_catalog, &Map.merge(&1, %{"supports_64bit" => true, "oid_64bit" => "1.3.6.1.2.1.31.1.1.1.6"}))
      ]

      polled = fn ->
        Repo.query!(
          """
          SELECT o.name, o.oid FROM platform.snmp_oid_configs o
          JOIN platform.snmp_targets t ON t.id = o.snmp_target_id WHERE t.host = $1 ORDER BY o.name
          """,
          ["#{id}.example.test"]
        ).rows
      end

      patch = fn attrs ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        user |> patch_settings(settings, attrs) |> json_response(200)
      end

      enable = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)

        assert {:ok, _} =
                 settings
                 |> Ash.Changeset.for_update(:set_metrics_enabled, %{enabled: true}, scope: scope)
                 |> Ash.update()
      end

      for save <- [
            fn -> patch.(%{"metrics_selected" => selection}) end,
            fn -> patch.(%{"metrics_enabled" => true}) end,
            fn -> assert {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope) end,
            fn -> assert {:ok, _} = InterfaceSettings.upsert(id, uid, %{metrics_enabled: true}, scope: scope) end,
            enable
          ] do
        put_catalog(id, uid, [@out_errors])
        {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
        assert polled.() == [out_errors]

        put_catalog(id, uid, [@out_errors | @octet_catalog])

        for charts <- [["network.packets_recv"], []] do
          patch.(%{"sysmon_metrics_selected" => charts})
          assert polled.() == [out_errors]
        end

        save.()
        assert polled.() == [["ifInOctets::#{uid}", ".1.3.6.1.2.1.2.2.1.10.102"], out_errors]

        put_catalog(id, uid, wide)
        save.()
        assert polled.() == [["ifInOctets::#{uid}", ".1.3.6.1.2.1.31.1.1.1.6.102"], out_errors]

        off = %{metrics_enabled: false, metrics_selected: []}
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
        assert polled.() == []
      end
    end

    test "an upsert of one SNMP field keeps the other, and only an empty selection asks for defaults", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:103"
      _polled? = polled_host_port(id, uid, 103)
      put_catalog(id, uid, @error_catalog ++ @octet_catalog)
      alert = "metric:alert:#{id}:#{uid}:ifInErrors"
      threshold = %{"comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}

      save = fn attrs ->
        {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        {settings.metrics_enabled, settings.metrics_selected, polled_names(id)}
      end

      rules = fn ->
        for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
          name = "metric:#{kind}:#{id}:#{uid}:ifInErrors"
          %{rows: [[enabled]]} = Repo.query!("SELECT enabled FROM platform.#{table} WHERE name = $1", [name])
          enabled
        end
      end

      octets = {true, ["ifInOctets"], ["ifInOctets::#{uid}"]}
      errors = {true, ["ifInErrors"], ["ifInErrors::#{uid}"]}

      {:ok, _} = InterfaceSettings.upsert(id, uid, %{favorited: true}, scope: scope)
      assert save.(%{metrics_enabled: true}) == octets
      assert save.(%{metrics_selected: ["ifInErrors"], metric_thresholds: %{"ifInErrors" => threshold}}) == errors
      assert rules.() == [true, true]
      Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [alert])

      for attrs <- [%{metrics_enabled: true}, %{metrics_selected: ["ifInErrors"]}] do
        assert save.(attrs) == errors
        assert rules.() == [true, false]
      end

      assert save.(%{metrics_enabled: true, metrics_selected: []}) == octets
      assert rules.() == [false, false]
      assert save.(%{metrics_enabled: false}) == {false, [], []}
    end

    test "asking for defaults replaces stored octets that discovery no longer offers, and a resave keeps them", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      uid = "ifindex:106"
      _polled? = polled_host_port(id, uid, 106)
      out_octets = %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16", "data_type" => "counter"}
      octets = ["ifInOctets", "ifOutOctets"]
      polled_octets = Enum.map(octets, &"#{&1}::#{uid}")

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings
      end

      patch = fn attrs -> patch_settings(user, stored.(), attrs).status == 200 end
      upsert = fn attrs -> match?({:ok, _}, InterfaceSettings.upsert(id, uid, attrs, scope: scope)) end

      for save <- [patch, upsert] do
        put_catalog(id, uid, [out_octets | @octet_catalog])
        assert upsert.(%{metrics_enabled: true, metrics_selected: octets})
        assert polled_names(id) == polled_octets

        put_catalog(id, uid, [%{"name" => "ifInErrors"}])
        refute save.(%{metrics_enabled: true, metrics_selected: []})
        assert {stored.().metrics_selected, polled_names(id)} == {octets, polled_octets}

        put_catalog(id, uid, @error_catalog)

        for attrs <- [%{metrics_enabled: true}, %{metrics_enabled: true, metrics_selected: octets}] do
          assert save.(attrs)
          assert {stored.().metrics_selected, polled_names(id)} == {octets, polled_octets}
        end

        assert save.(%{metrics_enabled: true, metrics_selected: []})
        assert {stored.().metrics_selected, polled_names(id)} == {["ifInErrors"], ["ifInErrors::#{uid}"]}
      end
    end

    test "a Sysmon counter submitted while SNMP collection is off is rejected and keeps the chart groups", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      uid = "ifindex:107"
      _polled? = polled_host_port(id, uid, 107)
      put_catalog(id, uid, @error_catalog)
      group = %{"id" => "errors", "name" => "Errors", "metrics" => ["ifInErrors"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_groups: [group]}, scope: scope)

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings
      end

      before = stored.()
      assert %{metrics_enabled: false, metrics_selected: [], metric_groups: [^group]} = before
      selection = %{metrics_selected: ["network.packets_recv"]}

      for attrs <- [selection, Map.put(selection, :metrics_enabled, false)] do
        assert patch_settings(user, before, attrs).status in 400..499
        assert {:error, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)

        assert Map.take(stored.(), [:metrics_enabled, :metrics_selected, :metric_groups]) ==
                 Map.take(before, [:metrics_enabled, :metrics_selected, :metric_groups])
      end

      assert patch_settings(user, before, %{sysmon_metrics_selected: ["network.packets_recv"]}).status == 200
      assert %{sysmon_metrics_selected: ["network.packets_recv"], metric_groups: [^group]} = stored.()
    end

    test "no action adds a Sysmon counter to the SNMP selection, and a stored one does not block other saves", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      uid = "ifindex:104"
      _polled? = polled_host_port(id, uid, 104)
      put_catalog(id, uid, @error_catalog)
      packets = "network.packets_recv"
      threshold = %{"comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}
      on = &%{metrics_enabled: true, metrics_selected: &1}
      errors = Map.put(on.(["ifInErrors"]), :metric_thresholds, %{"ifInErrors" => threshold})
      {:ok, _} = InterfaceSettings.upsert(id, uid, errors, scope: scope)

      Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [
        "metric:alert:#{id}:#{uid}:ifInErrors"
      ])

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings
      end

      polling = fn ->
        %{rows: rules} =
          Repo.query!(
            """
            SELECT enabled FROM platform.event_rules WHERE name = $1
            UNION ALL SELECT enabled FROM platform.stateful_alert_rules WHERE name = $2
            """,
            ["metric:event:#{id}:#{uid}:ifInErrors", "metric:alert:#{id}:#{uid}:ifInErrors"]
          )

        {stored.().metrics_selected, polled_names(id), rules}
      end

      before = polling.()
      assert before == {["ifInErrors"], ["ifInErrors::#{uid}"], [[true], [false]]}

      for catalog <- [@error_catalog, []], names <- [[packets], ["ifInErrors", packets]] do
        put_catalog(id, uid, catalog)
        rejected = patch_settings(user, stored.(), %{"metrics_selected" => names})
        assert rejected.status in 400..499
        assert rejected.resp_body =~ "sysmon_metrics_selected"

        fresh = Map.merge(%{device_id: id, interface_uid: "ifindex:105"}, on.(names))

        for result <- [
              InterfaceSettings.upsert(id, uid, on.(names), scope: scope),
              InterfaceSettings |> Ash.Changeset.for_create(:create, fresh, scope: scope) |> Ash.create()
            ] do
          assert {:error, error} = result
          assert Exception.message(error) =~ "sysmon_metrics_selected"
        end

        assert polling.() == before
      end

      put_catalog(id, uid, @error_catalog)
      user |> patch_settings(stored.(), %{"sysmon_metrics_selected" => [packets]}) |> json_response(200)
      assert stored.().sysmon_metrics_selected == [packets]
      assert polling.() == before

      legacy = ["ifInErrors", packets]

      Repo.update_all(
        from(s in "interface_settings", where: s.device_id == ^id and s.interface_uid == ^uid),
        set: [metrics_selected: legacy]
      )

      for attrs <- [on.(legacy), %{metrics_enabled: true}, %{tags: ["edge"]}] do
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        assert polling.() == put_elem(before, 0, legacy)
      end

      assert {:error, _} = InterfaceSettings.upsert(id, uid, on.([packets]), scope: scope)
      assert {:ok, _} = InterfaceSettings.upsert(id, uid, on.(["ifInErrors"]), scope: scope)
      assert polling.() == before
    end

    test "enabling or editing SNMP counters keeps a stored Sysmon counter for when the catalog is lost", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      uid = "ifindex:108"
      packets = "network.packets_recv"
      path = ~p"/devices/#{id}/interfaces/#{uid}"
      catalog = [@out_errors | @error_catalog]
      _polled? = polled_host_port(id, uid, 108)
      put_catalog(id, uid, catalog)
      alert = "metric:alert:#{id}:#{uid}:ifInErrors"
      threshold = %{"comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}
      group = %{"id" => "errors", "name" => "Errors", "metrics" => ["ifInErrors"]}

      {:ok, _} =
        InterfaceSettings.upsert(
          id,
          uid,
          %{
            metrics_enabled: true,
            metrics_selected: ["ifInErrors"],
            metric_thresholds: %{"ifInErrors" => threshold},
            metric_groups: [group]
          },
          scope: scope
        )

      Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [alert])

      store = fn attrs ->
        Repo.update_all(
          from(s in "interface_settings", where: s.device_id == ^id and s.interface_uid == ^uid),
          set: attrs
        )
      end

      state = fn ->
        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        %{rows: [[alert?]]} = Repo.query!("SELECT enabled FROM platform.stateful_alert_rules WHERE name = $1", [alert])

        {saved.metrics_selected, saved.sysmon_metrics_selected, saved.metric_thresholds, saved.metric_groups, alert?,
         polled_names(id)}
      end

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: scope,
          device_uid: id,
          favorited_interfaces: MapSet.new([uid]),
          metrics_enabled_interfaces: MapSet.new(),
          network_interfaces: [
            %{"interface_uid" => uid, "if_index" => 108, "available_metrics" => catalog, "metrics_enabled" => false}
          ]
        }
      }

      enables = [
        fn -> assert InterfaceData.bulk_update_metrics(scope, id, [uid], true, %{uid => :snmp}) == 1 end,
        fn ->
          queued = InterfaceRuntime.toggle_metrics(socket, uid, InterfaceRates)
          assert queued.assigns.interface_metrics_pending == %{uid => {true, :snmp}}
          token = queued.assigns.interface_metrics_flush_token
          InterfaceRuntime.flush_interface_metrics(queued, token, InterfaceRates)
        end,
        fn ->
          saved = InterfaceRuntime.enable_favorited_metrics(socket, InterfaceRates)
          assert saved.assigns.flash["info"] =~ "1 favorited"
        end
      ]

      mixed = ["ifInErrors", packets]
      toggle = &element(&1, "button[phx-click=toggle_metric][phx-value-metric='#{&2}']")

      for charts <- [nil, []], enable <- enables do
        store.(metrics_selected: mixed, sysmon_metrics_selected: charts)
        before = state.()
        enable.()
        assert state.() == before
        assert {^mixed, ^charts, _thresholds, [^group], false, _polled} = before
      end

      store.(metrics_selected: mixed, sysmon_metrics_selected: nil)
      {:ok, view, _html} = live(conn, path)
      view |> toggle.("ifOutErrors") |> render_click()
      assert elem(state.(), 0) == ["ifInErrors", "ifOutErrors", packets]
      view |> toggle.("ifOutErrors") |> render_click()
      assert {^mixed, nil, _thresholds, [^group], false, _polled} = state.()

      params = %{"name" => "ifOutErrors", "enabled" => "true", "comparison" => "gt", "value" => "5"}
      assert render_submit(view, "save_metric_settings", %{"metric" => params}) =~ "Metric settings saved"
      assert elem(state.(), 0) == ["ifInErrors", "ifOutErrors", packets]

      put_catalog(id, uid, [])
      {:ok, charts, _html} = live(conn, path)
      assert has_element?(charts, "button[phx-value-metric='#{packets}'][aria-pressed=true]")

      put_catalog(id, uid, catalog)
      store.(metrics_selected: [packets])
      assert InterfaceData.bulk_update_metrics(scope, id, [uid], true, %{uid => :snmp}) == 1
      assert MapSet.new(elem(state.(), 0)) == MapSet.new(["ifInErrors", "ifOutErrors", packets])

      {:ok, view, _html} = live(conn, path)
      for name <- ["ifInErrors", "ifOutErrors"], do: view |> toggle.(name) |> render_click()
      assert {[], nil, _thresholds, [], false, []} = state.()
    end

    test "deselecting the last counter that can be polled is rejected unless another is still polled", %{
      scope: scope,
      user: user,
      device_uid: id
    } do
      uid = "ifindex:101"
      _polled? = polled_host_port(id, uid, 101)
      poll_counter("#{id}-sibling", uid, "ifInOctets", 101)
      packets = %{"name" => "ifInUcastPkts", "oid" => "1.3.6.1.2.1.2.2.1.11", "data_type" => "counter"}
      partial = %{metrics_enabled: true, metrics_selected: ["ifInOctets", "ifOutErrors"]}

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings
      end

      patch = fn names ->
        case patch_settings(user, stored.(), %{"metrics_selected" => names}) do
          %{status: 200} -> :ok
          %{status: status} when status in 400..499 -> :rejected
        end
      end

      upsert = fn names ->
        case InterfaceSettings.upsert(id, uid, %{metrics_enabled: true, metrics_selected: names}, scope: scope) do
          {:ok, _} -> :ok
          {:error, _} -> :rejected
        end
      end

      for save <- [patch, upsert] do
        put_catalog(id, uid, [@out_errors])
        {:ok, _} = InterfaceSettings.upsert(id, uid, partial, scope: scope)

        for catalog <- [[@out_errors], [@out_errors, packets]] do
          put_catalog(id, uid, catalog)
          assert save.(["ifInOctets"]) == :rejected
          assert stored.().metrics_selected == partial.metrics_selected
          assert polled_names(id) == ["ifOutErrors::#{uid}"]
        end

        put_catalog(id, uid, [@out_errors | @octet_catalog])
        {:ok, _} = InterfaceSettings.upsert(id, uid, partial, scope: scope)
        put_catalog(id, uid, [@out_errors])
        assert save.(["ifInOctets"]) == :ok
        assert polled_names(id) == ["ifInOctets::#{uid}"]

        off = %{metrics_enabled: false, metrics_selected: []}
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
        assert polled_names(id) == []
      end
    end

    test "discovery that replaces the catalog during a save does not leave a chosen counter unpolled", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:99"
      _polled? = polled_host_port(id, uid, 99)
      sibling = "#{id}-sibling"
      poll_counter(sibling, uid, "ifInErrors", 99)
      off = %{metrics_enabled: false, metrics_selected: []}

      save = fn changeset ->
        changeset
        |> Ash.Changeset.before_action(fn changeset ->
          put_catalog(id, uid, @octet_catalog)
          changeset
        end)
        |> then(&if(&1.action_type == :update, do: Ash.update(&1), else: Ash.create(&1)))
      end

      for names <- [["ifInErrors"], []], opts <- [[], [context: %{metric_source: :snmp}], :update] do
        put_catalog(id, uid, @error_catalog)
        {:ok, stored} = InterfaceSettings.upsert(id, uid, off, scope: scope)
        drop_polled_errors(id, uid)
        attrs = %{metrics_enabled: true, metrics_selected: names}

        changeset =
          if opts == :update do
            Ash.Changeset.for_update(stored, :update, attrs, scope: scope)
          else
            key = %{device_id: id, interface_uid: uid}
            Ash.Changeset.for_create(InterfaceSettings, :upsert, Map.merge(key, attrs), [scope: scope] ++ opts)
          end

        assert {:ok, %{metrics_selected: ["ifInErrors"]}} = save.(changeset)
        assert polled_names(id) == ["ifInErrors::#{uid}"]
        assert polled_names(sibling) == ["ifInErrors::#{uid}"]
      end
    end

    test "turning off a port that was never on keeps its independent counter", %{scope: scope, device_uid: id} do
      uid = "ifindex:95"
      polled? = polled_host_port(id, uid, 95)
      port = from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid)
      Repo.update_all(port, set: [metadata: %{}])
      off = %{metrics_enabled: false, metrics_selected: []}

      disable = fn on? ->
        row = %{"interface_uid" => uid, "if_index" => 95, "available_metrics" => [], "metrics_enabled" => on?}

        %Socket{
          assigns: %{
            __changed__: %{},
            flash: %{},
            current_scope: scope,
            device_uid: id,
            favorited_interfaces: MapSet.new(),
            selected_interfaces: MapSet.new([uid]),
            metrics_enabled_interfaces: MapSet.new(),
            network_interfaces: [row]
          }
        }
        |> InterfaceRuntime.open_bulk_edit()
        |> InterfaceRuntime.apply_bulk_edit(%{"action" => "disable_metrics"}, InterfaceRates)
      end

      assert disable.(false).assigns.flash["info"] =~ "1 skipped"
      assert {:ok, nil} = InterfaceSettings.get_by_interface(id, uid, scope: scope, not_found_error?: false)
      assert polled?.()

      for _first_and_repeated <- 1..2 do
        assert {:ok, _} = InterfaceSettings.upsert(id, uid, off, scope: scope)
        assert polled?.()
      end

      put_catalog(id, uid, @error_catalog)
      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
      put_catalog(id, uid, [])
      assert disable.(true).assigns.flash["info"] =~ "1 interface(s)"
      assert polled_names(id) == []
    end

    test "a batch that rewrites targets and OIDs requests one refresh that reaches every poller", %{
      scope: scope,
      device_uid: id
    } do
      capture_config_requests()
      [first, second] = uids = ["ifindex:64", "ifindex:65"]
      _polled? = polled_host_port(id, first, 64)
      host = "#{id}.example.test"

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-02-01 00:00:00Z],
          device_id: id,
          interface_uid: second,
          if_index: 65,
          if_name: "testport65",
          device_ip: host
        }
      ])

      for uid <- uids do
        put_catalog(id, uid, [
          %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10", "data_type" => "counter"},
          %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16", "data_type" => "counter"}
        ])
      end

      # The profile reaches this device only through its explicit target.
      Repo.query!(
        """
        UPDATE platform.snmp_profiles SET agent_ids = ARRAY['agent-batch-01'], target_query = $2
        WHERE id = (SELECT snmp_profile_id FROM platform.snmp_targets WHERE host = $1)
        """,
        [host, ~s(in:devices uid:"#{id}-other")]
      )

      polled = fn ->
        Repo.query!(
          """
          SELECT o.name FROM platform.snmp_oid_configs o
          JOIN platform.snmp_targets t ON t.id = o.snmp_target_id WHERE t.host = $1 ORDER BY o.name
          """,
          [host]
        ).rows
      end

      scope_of_batch = MapSet.new([{:device, id}, {:agent, "agent-batch-01"}])
      sources = Map.new(["ifindex:99" | uids], &{&1, :snmp})

      assert InterfaceData.bulk_update_metrics(scope, id, ["ifindex:99" | uids], true, sources) == 2
      assert polled.() == for(name <- ["ifInOctets", "ifOutOctets"], uid <- uids, do: ["#{name}::#{uid}"])
      assert config_requests() == {1, scope_of_batch}

      one = %{metrics_enabled: true, metrics_selected: ["ifInOctets"]}
      {:ok, _} = InterfaceSettings.upsert(id, first, one, scope: scope)
      {count, _scope} = config_requests()
      assert count > 1

      assert InterfaceData.bulk_update_metrics(scope, id, uids, false, sources) == 2
      assert polled.() == []
      assert config_requests() == {1, scope_of_batch}
    end

    test "an explicit target without its own credential survives losing its last OID and is reused", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:83"
      host = "#{id}.example.test"
      _polled? = polled_host_port(id, uid, 83)
      put_catalog(id, uid, @error_catalog)
      Repo.query!("UPDATE platform.snmp_targets SET name = 'Edge Router 1', port = 1161 WHERE host = $1", [host])
      stored = "SELECT to_jsonb(t) - 'updated_at' FROM platform.snmp_targets t WHERE host = $1"
      targets = fn -> Repo.query!(stored, [host]).rows end

      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
      [[%{"name" => "Edge Router 1", "port" => 1161, "credential_secret_id" => nil}]] = explicit = targets.()

      for {attrs, names} <- [{%{metrics_enabled: false, metrics_selected: []}, []}, {on, ["ifInErrors::#{uid}"]}] do
        {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        assert polled_names(id) == names
        assert targets.() == explicit
      end
    end

    test "a failed save whose settings reload also fails rejects toggles until settings load", %{
      scope: scope,
      device_uid: id
    } do
      uid = "ifindex:84"
      _polled? = polled_host_port(id, uid, 84)
      counters = ["network.bytes_recv"]
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{sysmon_metrics_selected: counters}, scope: scope)

      row = %{"interface_uid" => uid, "if_index" => 84, "metadata" => %{"source" => "sysmon"}}

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: scope,
          device_uid: id,
          favorited_interfaces: MapSet.new(),
          metrics_enabled_interfaces: MapSet.new([uid]),
          network_interfaces: [Map.put(row, "metrics_enabled", true)]
        }
      }

      rename = &"ALTER TABLE platform.interface_settings RENAME COLUMN #{&1} TO #{&2}"
      toggle = &InterfaceRuntime.toggle_metrics(&1, uid, InterfaceRates)

      flush =
        &InterfaceRuntime.flush_interface_metrics(&1, &1.assigns.interface_metrics_flush_token, InterfaceRates)

      queued = toggle.(socket)
      Repo.query!(rename.("metric_groups", "metric_groups_held"))
      failed = flush.(queued)
      assert [%{"metrics_enabled" => false}] = failed.assigns.network_interfaces
      rejected = toggle.(failed)
      assert rejected.assigns.flash["error"] =~ "Interface settings could not be loaded"
      assert rejected.assigns.interface_metrics_pending == %{}

      Repo.query!(rename.("metric_groups_held", "metric_groups"))
      {:ok, kept} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert kept.sysmon_metrics_selected == counters
      saved = flush.(queued)
      assert toggle.(saved).assigns.interface_metrics_pending == %{uid => {true, :sysmon}}
    end

    test "enabling SNMP favorites leaves a hidden Sysmon favorite hidden", %{
      scope: scope,
      device_uid: id,
      interface_uid: snmp_uid
    } do
      host_uid = "ifindex:53"

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-02-01 00:00:00Z],
          device_id: id,
          interface_uid: host_uid,
          if_index: 53,
          if_name: "testport",
          metadata: %{"source" => "sysmon"}
        }
      ])

      for uid <- [host_uid, snmp_uid] do
        {:ok, _} = InterfaceSettings.upsert(id, uid, %{favorited: true, metrics_enabled: false}, scope: scope)
      end

      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: scope,
          device_uid: id,
          favorited_interfaces: MapSet.new([host_uid, snmp_uid]),
          network_interfaces: [
            %{"interface_uid" => host_uid, "if_index" => 53, "metadata" => %{"source" => "sysmon"}},
            %{"interface_uid" => snmp_uid, "if_index" => 1, "available_metrics" => @octet_catalog}
          ]
        }
      }

      socket = InterfaceRuntime.enable_favorited_metrics(socket, InterfaceRates)
      assert socket.assigns.metrics_enabled_interfaces == MapSet.new([snmp_uid])

      assert {:ok, %{metrics_enabled: false, metrics_selected: []}} =
               InterfaceSettings.get_by_interface(id, host_uid, scope: scope)

      assert {:ok, %{metrics_enabled: true, metrics_selected: ["ifInOctets", "ifOutOctets"]}} =
               InterfaceSettings.get_by_interface(id, snmp_uid, scope: scope)
    end

    test "allows saving manual Internet egress designation and enforces viewer RBAC", %{
      conn: conn,
      scope: scope,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      assert has_element?(view, "#interface-egress-form")

      html =
        view
        |> form("#interface-egress-form", %{
          "egress" => %{
            "internet_egress" => "true",
            "egress_upstream_asn" => "174",
            "egress_vantage_id" => "vantage-1b3a6111",
            "egress_port_speed_mbps" => "10000"
          }
        })
        |> render_submit()

      assert html =~ "Internet Egress"
      assert html =~ "AS174"
      assert html =~ "10 Gbps"

      {:ok, saved} =
        InterfaceSettings.get_by_interface(device_uid, interface_uid, scope: scope)

      assert saved.internet_egress == true
      assert saved.egress_upstream_asn == 174
      assert saved.egress_vantage_id == "vantage-1b3a6111"
      assert saved.egress_port_speed_mbps == 10_000

      viewer = AshTestHelpers.viewer_user_fixture()
      viewer_conn = log_in_user(build_conn(), viewer)

      {:ok, viewer_view, viewer_html} =
        live(viewer_conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      refute has_element?(viewer_view, "#interface-egress-form")
      assert viewer_html =~ "Internet Egress"
      assert viewer_html =~ "AS174"
    end
  end

  describe "interface threshold configuration" do
    setup %{conn: conn} do
      device_uid = "test-device-threshold-#{System.unique_integer([:positive])}"
      interface_uid = "test-interface-threshold-#{System.unique_integer([:positive])}"

      Repo.insert_all("ocsf_devices", [
        %{
          uid: device_uid,
          type_id: 0,
          hostname: "test-host-threshold",
          is_available: true,
          first_seen_time: ~U[2100-01-01 00:00:00Z],
          last_seen_time: ~U[2100-01-01 00:00:00Z]
        }
      ])

      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-01-01 00:00:00Z],
          device_id: device_uid,
          interface_uid: interface_uid,
          if_name: "eth1",
          if_descr: "Test Interface for Thresholds",
          if_type_name: "ethernetCsmacd",
          if_oper_status: 1,
          if_admin_status: 1,
          speed_bps: 1_000_000_000,
          if_index: 2,
          available_metrics: [
            %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10", "category" => "traffic"},
            %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16", "category" => "traffic"}
          ]
        }
      ])

      {:ok, conn: conn, device_uid: device_uid, interface_uid: interface_uid}
    end

    test "shows threshold configuration section", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, _lv, html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      assert html =~ "Metrics Collection"
      assert html =~ "Available Metrics"
    end

    test "can enable threshold alerting", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Open metric settings modal via the Available Metrics card
      view
      |> element(
        "div[phx-click=open_metric_modal][phx-value-metric='ifInOctets']",
        "Inbound Traffic"
      )
      |> render_click()

      assert render(view) =~ "Configure ifInOctets metric"

      # Enable a concrete threshold config (comparison + value) and enable alert promotion.
      view
      |> element("#metric-settings-form")
      |> render_submit(%{
        "metric" => %{
          "name" => "ifInOctets",
          "enabled" => "true",
          "threshold_type" => "absolute",
          "comparison" => "gt",
          "value" => "1000",
          "duration_seconds" => "0",
          "event_severity" => "warning",
          "event_message" => "",
          "alert_enabled" => "true",
          "alert_threshold" => "2",
          "alert_window_seconds" => "60",
          "alert_cooldown_seconds" => "60",
          "alert_renotify_seconds" => "300",
          "alert_severity" => "critical",
          "alert_title" => "",
          "alert_description" => ""
        }
      })

      html = render(view)
      assert html =~ "Configure ifInOctets metric" or html =~ "Enabled"
    end

    test "unchecking the event box removes the threshold line and disables its generated rules", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      limit = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24}
      threshold = Map.merge(limit, %{"enabled" => true, "alert" => %{"enabled" => true}})
      settings = %{metrics_enabled: true, metric_thresholds: %{"ifInOctets" => threshold}}
      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)

      rules_enabled = fn ->
        for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
          name = "metric:#{kind}:#{id}:#{uid}:ifInOctets"
          %{rows: [[enabled]]} = Repo.query!("SELECT enabled FROM platform.#{table} WHERE name = $1", [name])
          enabled
        end
      end

      line = "[data-testid=timeseries-reference-line][data-reference-series=ifHCInOctets]"
      checked = "input[type=checkbox][name='metric[enabled]'][checked]"

      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
      assert has_element?(view, line)
      assert rules_enabled.() == [true, true]

      render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
      assert has_element?(view, checked)
      unchecked = [metric: %{enabled: "false"}]
      view |> form("#metric-settings-form", unchecked) |> render_change()
      refute has_element?(view, checked)
      view |> form("#metric-settings-form", unchecked) |> render_submit()

      {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      assert %{"enabled" => false, "comparison" => "gt"} = saved.metric_thresholds["ifInOctets"]
      refute has_element?(view, line)
      assert rules_enabled.() == [false, false]

      render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
      refute has_element?(view, checked)
      view |> form("#metric-settings-form", metric: %{enabled: "true"}) |> render_submit()
      assert has_element?(view, line)
      assert rules_enabled.() == [true, true]

      disabled = %{enabled: false, comparison: "gt", value: 24, alert: %{enabled: true}}
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_thresholds: %{"ifInOctets" => disabled}}, scope: scope)
      assert rules_enabled.() == [false, false]
    end

    test "a threshold keeps its type while the link speed is unknown", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      percentage = %{"threshold_type" => "percentage", "comparison" => "gt", "value" => 80}
      untyped = Map.delete(percentage, "threshold_type")
      speed = from(i in "discovered_interfaces", where: i.device_id == ^id and i.interface_uid == ^uid)

      store = fn metric, threshold ->
        attrs = %{metrics_enabled: true, metric_thresholds: %{metric => threshold}}
        {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
      end

      save = fn metric, params ->
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        render_click(view, "open_metric_modal", %{"metric" => metric})
        view |> form("#metric-settings-form") |> render_change(%{"metric" => params})
        view |> form("#metric-settings-form") |> render_submit(%{"metric" => params})
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        saved = settings.metric_thresholds[metric]
        {saved["enabled"], saved["threshold_type"], saved["value"]}
      end

      store.("ifInOctets", untyped)
      assert {nil, nil, 80} == save.("ifInOctets", %{})
      assert {false, nil, 80} == save.("ifInOctets", %{"enabled" => "false"})

      Repo.update_all(speed, set: [speed_bps: nil])

      for metric <- ["ifInOctets", "ifOutOctets"] do
        store.(metric, percentage)
        assert {false, "percentage", 80.0} == save.(metric, %{"enabled" => "false"})
        assert {true, "percentage", 80.0} == save.(metric, %{"enabled" => "true"})
        assert {true, "absolute", 80.0} == save.(metric, %{"threshold_type" => "absolute"})
        assert {true, "absolute", 80.0} == save.(metric, %{"threshold_type" => "percentage"})
      end
    end

    test "a threshold form saves only what the operator changed in it", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      put_catalog(id, uid, @error_catalog)

      alert = %{
        "enabled" => true,
        "window_seconds" => 120,
        "bucket_seconds" => 30,
        "event_message" => "Synthetic alert",
        "description" => "First line\nsecond line"
      }

      sparse = %{"comparison" => "GT", "value" => 5, "event" => %{"severity" => "high", "log_name" => "test"}}
      threshold = Map.put(sparse, "alert", alert)
      on = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings.metric_thresholds["ifInErrors"]
      end

      rules = fn ->
        for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
          name = "metric:#{kind}:#{id}:#{uid}:ifInErrors"
          %{rows: [[enabled]]} = Repo.query!("SELECT enabled FROM platform.#{table} WHERE name = $1", [name])
          enabled
        end
      end

      disable_alert = fn ->
        Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = false WHERE name = $1", [
          "metric:alert:#{id}:#{uid}:ifInErrors"
        ])
      end

      submit = fn params ->
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        render_click(view, "open_metric_modal", %{"metric" => "ifInErrors"})
        html = view |> form("#metric-settings-form", metric: params) |> render_submit()
        assert html =~ "Metric settings saved"
      end

      for config <- [threshold, %{"comparison" => "gt", "value" => 5, "alert" => %{"enabled" => true}}] do
        attrs = Map.put(on, :metric_thresholds, %{"ifInErrors" => config})
        {:ok, _} = InterfaceSettings.upsert(id, uid, attrs, scope: scope)
        assert rules.() == [true, true]
        disable_alert.()

        submit.(%{})
        assert stored.() == config
        assert rules.() == [true, false]
      end

      {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_thresholds: %{"ifInErrors" => threshold}}, scope: scope)
      submit.(%{value: "9", alert_title: "Synthetic title"})

      assert stored.() == %{threshold | "value" => 9.0, "alert" => Map.put(alert, "title", "Synthetic title")}
      assert rules.() == [true, true]

      submit.(%{alert_title: "", alert_description: ""})
      assert stored.() == %{threshold | "value" => 9.0, "alert" => Map.delete(alert, "description")}
    end

    test "an explicit severity edit replaces a numeric override that other edits keep", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      event = %{"severity" => "info", "severity_id" => 5, "log_name" => "test"}
      threshold = %{"comparison" => "gt", "value" => 24, "event" => event}
      settings = %{metrics_enabled: true, metric_thresholds: %{"ifInOctets" => threshold}}
      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
      line = &"[data-testid=timeseries-reference-line][data-reference-severity=#{&1}]"
      option = &"select[name='metric[event_severity]'] option[selected][value=#{&1}]"

      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

      submit = fn params ->
        view |> form("#metric-settings-form", metric: params) |> render_submit()
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
        settings.metric_thresholds["ifInOctets"]
      end

      render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
      assert has_element?(view, option.("critical"))
      assert has_element?(view, line.("critical"))

      assert submit.(%{}) == threshold
      assert submit.(%{value: "25"}) == %{threshold | "value" => 25}
      assert has_element?(view, option.("critical"))

      warning = %{"severity" => "warning", "log_name" => "test"}
      edited = Map.merge(threshold, %{"value" => 25, "severity" => "warning", "event" => warning})
      assert submit.(%{event_severity: "warning"}) == edited
      assert has_element?(view, option.("warning"))
      assert has_element?(view, line.("warning"))
      refute has_element?(view, line.("critical"))
    end

    test "a threshold with an unsupported comparison can be opened and corrected beside a healthy one", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      healthy = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24}
      invalid = %{healthy | "comparison" => %{"op" => "gt"}}
      thresholds = %{"ifInOctets" => healthy, "ifOutOctets" => invalid}
      settings = %{metrics_enabled: true, metrics_selected: Map.keys(thresholds), metric_thresholds: thresholds}
      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
      line = &"[data-testid=timeseries-reference-line][data-reference-series=#{&1}]"

      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

      submit = fn params ->
        render_click(view, "open_metric_modal", %{"metric" => "ifOutOctets"})
        view |> form("#metric-settings-form", metric: params) |> render_submit()
        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        assert has_element?(view, line.("ifHCInOctets"))
        saved.metric_thresholds
      end

      assert submit.(%{}) == thresholds
      refute has_element?(view, line.("ifHCOutOctets"))

      assert submit.(%{comparison: "gt"}) == %{thresholds | "ifOutOctets" => healthy}
      assert has_element?(view, line.("ifHCOutOctets"))
    end

    test "a malformed threshold stays inactive until its form corrects it", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      alert = %{"enabled" => true}
      healthy = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24, "alert" => alert}
      both = ["ifInOctets", "ifOutOctets"]

      enabled_rules = fn ->
        %{rows: rows} =
          Repo.query!(
            """
            SELECT name FROM platform.event_rules WHERE enabled
            UNION ALL SELECT name FROM platform.stateful_alert_rules WHERE enabled
            """,
            []
          )

        Enum.sort(for [name] <- rows, String.contains?(name, ":#{id}:#{uid}:"), do: name)
      end

      rule_names = fn counters ->
        Enum.sort(for kind <- ["alert", "event"], name <- counters, do: "metric:#{kind}:#{id}:#{uid}:#{name}")
      end

      for malformed <- [
            "gt 5",
            %{healthy | "comparison" => %{"op" => "gt"}},
            %{healthy | "value" => [24]},
            %{healthy | "value" => "24oops"},
            %{healthy | "threshold_type" => 5, "value" => "24oops"},
            Map.put(healthy, "enabled", 0)
          ] do
        thresholds = %{"ifInOctets" => healthy, "ifOutOctets" => malformed}
        settings = %{metrics_enabled: true, metrics_selected: ["ifInOctets"], metric_thresholds: thresholds}
        {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

        submit = fn params ->
          render_click(view, "open_metric_modal", %{"metric" => "ifOutOctets"})
          view |> form("#metric-settings-form", metric: params) |> render_submit()
          {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
          assert saved.metric_thresholds["ifInOctets"] == healthy
          {saved.metrics_selected, saved.metric_thresholds["ifOutOctets"]}
        end

        assert submit.(%{}) == {["ifInOctets"], malformed}
        assert {["ifInOctets"], %{"event" => %{"message" => "Synthetic"}}} = submit.(%{event_message: "Synthetic"})
        assert enabled_rules.() == rule_names.(["ifInOctets"])

        corrected = %{
          enabled: "true",
          threshold_type: "absolute",
          comparison: "gt",
          value: "24",
          alert_enabled: "true"
        }

        assert {^both, %{"comparison" => "gt", "value" => value}} = submit.(corrected)
        assert value == 24
        assert enabled_rules.() == rule_names.(both)
      end
    end

    test "an unchanged threshold form keeps a stored value the browser would blank", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      stored = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => " 500.5 "}

      settings = %{
        metrics_enabled: true,
        metrics_selected: ["ifInOctets"],
        metric_thresholds: %{"ifInOctets" => stored}
      }

      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

      render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
      assert has_element?(view, ~s(#metric-settings-form input[name="metric[value]"][value="500.5"]))
      view |> form("#metric-settings-form") |> render_submit()

      assert {:ok, %{metric_thresholds: %{"ifInOctets" => ^stored}}} =
               InterfaceSettings.get_by_interface(id, uid, scope: scope)

      assert %{rows: [[true]]} =
               Repo.query!("SELECT enabled FROM platform.event_rules WHERE name = $1", [
                 "metric:event:#{id}:#{uid}:ifInOctets"
               ])
    end

    test "a stored duration with a unit is shown, kept by other saves and can be set to zero", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()

      stored = %{
        "threshold_type" => "absolute",
        "comparison" => "gt",
        "value" => 24,
        "duration_seconds" => "120s"
      }

      settings = %{
        metrics_enabled: true,
        metrics_selected: ["ifInOctets"],
        metric_thresholds: %{"ifInOctets" => stored}
      }

      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

      submit = fn params ->
        render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
        view |> form("#metric-settings-form", metric: params) |> render_submit()
        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        saved.metric_thresholds["ifInOctets"]
      end

      render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
      assert has_element?(view, ~s(#metric-settings-form input[name="metric[duration_seconds]"][value="120"]))

      assert submit.(%{}) == stored
      assert submit.(%{value: "25"}) == %{stored | "value" => 25}
      assert submit.(%{duration_seconds: "0"}) == %{stored | "value" => 25, "duration_seconds" => 0}
    end

    test "whole numbers are saved however the browser spells them, and others change nothing", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      limit = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24, "duration_seconds" => "120s"}

      settings = %{
        metrics_enabled: true,
        metrics_selected: ["ifInOctets"],
        metric_thresholds: %{"ifInOctets" => Map.put(limit, "alert", %{"enabled" => true})}
      }

      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

      submit = fn params ->
        render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
        html = view |> form("#metric-settings-form", metric: params) |> render_submit()
        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        {html, saved.metric_thresholds["ifInOctets"]}
      end

      {html, saved} =
        submit.(%{
          value: ".5",
          duration_seconds: "1e2",
          alert_threshold: "2.0",
          alert_window_seconds: "90.0",
          alert_cooldown_seconds: "6e1",
          alert_renotify_seconds: "0.0"
        })

      assert html =~ "Metric settings saved"
      assert %{"value" => 0.5, "duration_seconds" => 100, "alert" => alert} = saved

      assert alert == %{
               "enabled" => true,
               "threshold" => 2,
               "window_seconds" => 90,
               "cooldown_seconds" => 60,
               "renotify_seconds" => 0
             }

      assert Repo.query!(
               """
               SELECT threshold, window_seconds, cooldown_seconds, renotify_seconds
               FROM platform.stateful_alert_rules WHERE name = $1
               """,
               ["metric:alert:#{id}:#{uid}:ifInOctets"]
             ).rows == [[2, 90, 60, 0]]

      assert {html, ^saved} = submit.(%{value: "9", alert_window_seconds: "90.5"})
      assert html =~ "Window must be a whole number of at least 1."
    end

    test "a blank alert severity survives saves that do not choose one", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      healthy = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24}

      for blank <- [[], %{}, "", true] do
        alert = %{"enabled" => true, "severity" => blank, "log_name" => "test"}
        threshold = Map.put(healthy, "alert", alert)

        settings = %{
          metrics_enabled: true,
          metrics_selected: ["ifInOctets"],
          metric_thresholds: %{"ifInOctets" => threshold}
        }

        {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")

        submit = fn params ->
          render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
          view |> form("#metric-settings-form", metric: params) |> render_submit()
          {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
          assert saved.metrics_selected == ["ifInOctets"]
          saved.metric_thresholds["ifInOctets"]
        end

        assert submit.(%{}) == threshold
        titled = Map.put(alert, "title", "Synthetic")
        assert submit.(%{alert_title: "Synthetic"}) == %{threshold | "alert" => titled}

        corrected = %{threshold | "alert" => %{titled | "severity" => "critical"}}
        assert submit.(%{alert_severity: "critical"}) == corrected
        assert submit.(%{}) == corrected
      end
    end

    test "a threshold form opened before its counter was deselected does not turn it back on", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      counters = [ifInOctets: 1, ifOutOctets: 2, ifHCInOctets: 3, ifHCOutOctets: 4]
      uid = "ifindex:96"
      _polled? = polled_host_port(id, uid, 96)
      put_catalog(id, uid, for({name, index} <- counters, do: %{"name" => "#{name}", "oid" => "1.3.6.1.4.1.#{index}"}))
      path = ~p"/devices/#{id}/interfaces/#{uid}"

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        {settings.metrics_selected, settings.metric_thresholds, polled_names(id)}
      end

      rules = fn name ->
        for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
          rule = "metric:#{kind}:#{id}:#{uid}:#{name}"
          %{rows: [[enabled]]} = Repo.query!("SELECT enabled FROM platform.#{table} WHERE name = $1", [rule])
          enabled
        end
      end

      for {name, _index} <- counters do
        name = "#{name}"
        limit = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => "5"}
        params = Map.merge(limit, %{"name" => name, "enabled" => "true", "alert_enabled" => "true"})
        save = &render_submit(&1, "save_metric_settings", %{"metric" => params})
        toggle = "button[phx-click=toggle_metric][phx-value-metric='#{name}']"

        {:ok, first, _html} = live(conn, path)
        assert save.(first) =~ "Metric settings saved"
        assert {[^name], %{^name => %{"enabled" => true}}, [_ | _]} = stored.()
        assert rules.(name) == [true, true]

        {:ok, stale, _html} = live(conn, path)
        {:ok, newer, _html} = live(conn, path)
        newer |> element(toggle) |> render_click()
        assert {[], _thresholds, []} = deselected = stored.()

        assert save.(stale) =~ "changed after this form was opened"
        assert stored.() == deselected

        {:ok, reloaded, _html} = live(conn, path)
        render_click(reloaded, "open_metric_modal", %{"metric" => name})
        assert reloaded |> form("#metric-settings-form") |> render_submit() =~ "Metric settings saved"
        assert stored.() == deselected
        assert rules.(name) == [false, false]

        render_click(reloaded, "open_metric_modal", %{"metric" => name})
        reloaded |> form("#metric-settings-form", metric: %{value: "6"}) |> render_submit()
        assert {[^name], %{^name => %{"value" => 6.0}}, [_ | _]} = stored.()
        assert rules.(name) == [true, true]
        reloaded |> element(toggle) |> render_click()
      end
    end

    test "a threshold form opened before that threshold changed shows the new values instead of replacing them", %{
      conn: conn,
      scope: scope,
      device_uid: id
    } do
      use_interface_rates()
      names = ~w(ifInOctets ifHCInOctets ifOutOctets ifHCOutOctets)
      uid = "ifindex:97"
      _polled? = polled_host_port(id, uid, 97)
      catalog = for {name, index} <- Enum.with_index(names, 1), do: %{"name" => name, "oid" => "1.3.6.1.4.1.#{index}"}
      put_catalog(id, uid, catalog)

      config = fn value, enabled ->
        %{"enabled" => enabled, "threshold_type" => "absolute", "comparison" => "gt", "value" => value}
      end

      initial = Map.new(names, &{&1, config.(5, true)})
      on = %{metrics_enabled: true, metrics_selected: names, metric_thresholds: initial}

      stored = fn ->
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings.metric_thresholds
      end

      submit = fn view, name ->
        params = Map.put(config.("7", "true"), "name", name)
        render_submit(view, "save_metric_settings", %{"metric" => params})
      end

      for {name, changed, unrelated} <- [
            {"ifInOctets", "ifInOctets", "ifOutOctets"},
            {"ifHCInOctets", "ifInOctets", "ifHCOutOctets"},
            {"ifOutOctets", "ifHCOutOctets", "ifInOctets"},
            {"ifHCOutOctets", "ifHCOutOctets", "ifHCInOctets"}
          ] do
        {:ok, _} = InterfaceSettings.upsert(id, uid, on, scope: scope)
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        render_click(view, "open_metric_modal", %{"metric" => name})

        newer = %{initial | changed => config.(9, false)}
        {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_thresholds: newer}, scope: scope)
        assert submit.(view, name) =~ "changed after this form was opened"
        assert stored.() == newer

        assert has_element?(view, "#metric-settings-form input[type=checkbox][name='metric[enabled]'][checked]") ==
                 newer[name]["enabled"]

        newer = %{newer | unrelated => config.(11, false)}
        {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_thresholds: newer}, scope: scope)
        assert submit.(view, name) =~ "Metric settings saved"
        saved = stored.()
        assert %{"enabled" => true, "value" => value} = saved[name]
        assert value == 7
        assert Map.delete(saved, name) == Map.delete(newer, name)
      end
    end

    test "only octet counters accept a percentage, and a stored one elsewhere is flagged and kept", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      names = ~w(ifHCInOctets ifInErrors ifOutDiscards ifHCOutUcastPkts)
      catalog = for {name, index} <- Enum.with_index(names, 1), do: %{"name" => name, "oid" => "1.3.6.1.4.1.#{index}"}
      put_catalog(id, uid, catalog)
      limit = %{"comparison" => "gt", "value" => "80"}
      percentage = Map.put(limit, "threshold_type", "percentage")
      radio = "#metric-settings-form input[type=radio][value=percentage]"

      open = fn metric ->
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        {view, render_click(view, "open_metric_modal", %{"metric" => metric})}
      end

      save = fn view, metric, params ->
        view |> form("#metric-settings-form") |> render_change(%{"metric" => params})
        view |> form("#metric-settings-form") |> render_submit(%{"metric" => params})
        {:ok, settings} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        settings.metric_thresholds[metric]["threshold_type"]
      end

      units = %{"ifInErrors" => "errors/s", "ifOutDiscards" => "packets/s", "ifHCOutUcastPkts" => "packets/s"}

      for {metric, unit} <- units do
        {view, html} = open.(metric)
        assert html =~ "Absolute (#{unit})"
        assert has_element?(view, radio <> "[disabled]")
        assert save.(view, metric, percentage) == "absolute"
      end

      {view, html} = open.("ifHCInOctets")
      assert html =~ "Absolute (B/s)"
      refute has_element?(view, radio <> "[disabled]")
      assert save.(view, "ifHCInOctets", percentage) == "percentage"
      refute render(view) =~ "Threshold skipped"

      stored = %{"ifInErrors" => %{percentage | "value" => 80}}
      assert {:error, _} = InterfaceSettings.upsert(id, uid, %{metric_thresholds: stored}, scope: scope)

      Repo.query!(
        "UPDATE platform.interface_settings SET metric_thresholds = $3 WHERE device_id = $1 AND interface_uid = $2",
        [id, uid, stored]
      )

      {view, html} = open.("ifInErrors")
      assert html =~ "Threshold skipped"
      assert html =~ "Select Absolute to use the threshold."
      assert save.(view, "ifInErrors", %{"enabled" => "false"}) == "percentage"
      assert render(view) =~ "Threshold skipped"

      {view, _html} = open.("ifInErrors")
      assert save.(view, "ifInErrors", %{"threshold_type" => "absolute"}) == "absolute"
      refute render(view) =~ "Threshold skipped"
    end
  end

  describe "composite charts metric grouping" do
    setup %{conn: conn} do
      device_uid = "test-device-groups-#{System.unique_integer([:positive])}"
      interface_uid = "test-interface-groups-#{System.unique_integer([:positive])}"

      Repo.insert_all("ocsf_devices", [
        %{
          uid: device_uid,
          type_id: 0,
          hostname: "test-host-groups",
          is_available: true,
          first_seen_time: ~U[2100-01-01 00:00:00Z],
          last_seen_time: ~U[2100-01-01 00:00:00Z]
        }
      ])

      # Insert interface with available metrics
      Repo.insert_all("discovered_interfaces", [
        %{
          timestamp: ~U[2100-01-01 00:00:00Z],
          device_id: device_uid,
          interface_uid: interface_uid,
          if_name: "eth2",
          if_descr: "Test Interface for Metric Groups",
          if_type_name: "ethernetCsmacd",
          if_oper_status: 1,
          if_admin_status: 1,
          speed_bps: 1_000_000_000,
          if_index: 3,
          available_metrics: [
            %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10", "category" => "traffic"},
            %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16", "category" => "traffic"},
            %{"name" => "ifInErrors", "oid" => "1.3.6.1.2.1.2.2.1.14", "category" => "errors"},
            %{"name" => "ifOutErrors", "oid" => "1.3.6.1.2.1.2.2.1.20", "category" => "errors"}
          ]
        }
      ])

      {:ok, conn: conn, device_uid: device_uid, interface_uid: interface_uid}
    end

    # ============================================================================
    # Task 7.2: Integration tests for composite charts metric grouping
    # See interface_live_metrics_test.exs for unit tests
    # ============================================================================
    test "shows composite charts section", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, _lv, html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      assert html =~ "Composite Charts"
      assert html =~ "New Group"
    end

    test "can open group creation modal", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Click New Group button
      view
      |> element("button[phx-click=open_group_modal]")
      |> render_click()

      html = render(view)
      assert html =~ "Create Chart Group"
      assert html =~ "Group Name"
    end

    test "SNMP chart groups keep high-capacity rates and the configured threshold", %{
      conn: conn,
      scope: scope,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      use_interface_rates()

      settings = %{
        metrics_enabled: true,
        metric_thresholds: %{"ifInOctets" => %{"enabled" => true, "comparison" => "GT", "value" => "24"}}
      }

      {:ok, _} = InterfaceSettings.upsert(device_uid, interface_uid, settings, scope: scope)
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Open modal
      view
      |> element("button[phx-click=open_group_modal]")
      |> render_click()

      # Submit form with group data
      view
      |> element("#chart-group-form")
      |> render_submit(%{
        "group" => %{
          "id" => "",
          "name" => "Traffic",
          "metrics" => %{"ifInOctets" => "true", "ifOutOctets" => "true"}
        }
      })

      html = render(view)
      # Modal should close and group should appear
      assert html =~ "Traffic"
      assert html =~ "Inbound Traffic"

      assert combined_rates(html) == [
               {"Inbound Traffic", "bytes_per_sec", 27.0},
               {"Outbound Traffic", "bytes_per_sec", 19.0}
             ]

      line = "[data-testid=timeseries-reference-line][data-reference-series=ifHCInOctets]"
      assert has_element?(view, line <> "[data-reference-label$=' > 24']")
      assert html =~ "Outbound Traffic"
    end

    test "a deselected counter keeps its group and threshold but shows neither as active", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      use_interface_rates()
      group = %{"id" => "traffic", "name" => "Traffic", "metrics" => ["ifInOctets", "ifOutOctets"]}
      threshold = %{"comparison" => "gt", "value" => 24, "alert" => %{"enabled" => true}}
      both = ["ifInOctets", "ifOutOctets"]

      settings = %{
        metrics_enabled: true,
        metrics_selected: both,
        metric_groups: [group],
        metric_thresholds: %{"ifInOctets" => threshold}
      }

      {:ok, _} = InterfaceSettings.upsert(id, uid, settings, scope: scope)
      {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
      html = render_async(view)
      rates = combined_rates(html)
      assert [{"Inbound Traffic", _, 27.0}, {"Outbound Traffic", _, 19.0}] = rates

      toggle = fn ->
        view |> element("button[phx-click=toggle_metric][phx-value-metric=ifInOctets]") |> render_click()
      end

      shown = fn ->
        card = "div[phx-click=open_metric_modal][phx-value-metric=ifInOctets]"

        for selector <- [
              "[data-testid=timeseries-reference-line]",
              card <> " [title='Events are on']",
              card <> " [title='Alerts are on']"
            ],
            do: has_element?(view, selector)
      end

      assert shown.() == [true, true, true]

      for {selected, active} <- [{["ifOutOctets"], false}, {both, true}] do
        html = toggle.()
        assert shown.() == [active, active, active]
        assert combined_rates(html) == rates

        {:ok, saved} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        assert saved.metrics_selected == selected
        assert saved.metric_groups == [group]
        assert saved.metric_thresholds == %{"ifInOctets" => threshold}

        render_click(view, "open_metric_modal", %{"metric" => "ifInOctets"})
        assert has_element?(view, "#metric-settings-form input[name='metric[value]'][value='24']")
        render_click(view, "close_metric_modal")
      end
    end

    test "editing a group keeps members the catalog no longer lists until they are unchecked", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      inbound = %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10", "category" => "traffic"}
      group = %{"id" => "traffic", "name" => "Traffic", "metrics" => ["ifInOctets", "ifOutOctets"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{metrics_enabled: true, metric_groups: [group]}, scope: scope)

      save = fn catalog, params ->
        put_catalog(id, uid, catalog)
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        view |> element("[phx-click=open_group_modal][phx-value-group_id=traffic]") |> render_click()
        view |> form("#chart-group-form") |> render_change(%{"group" => params})
        view |> form("#chart-group-form") |> render_submit(%{"group" => params})
        {:ok, %{metric_groups: [saved]}} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
        {saved["name"], saved["metrics"]}
      end

      assert save.([inbound], %{"name" => "Port traffic"}) == {"Port traffic", ["ifInOctets", "ifOutOctets"]}
      assert save.([], %{"name" => "Uplink"}) == {"Uplink", ["ifInOctets", "ifOutOctets"]}
      assert save.([inbound], %{"metrics" => %{"ifInOctets" => "false"}}) == {"Uplink", ["ifOutOctets"]}

      swapped = %{"ifInOctets" => "true", "ifOutOctets" => "false"}
      assert save.([inbound], %{"metrics" => swapped}) == {"Uplink", ["ifInOctets"]}
    end

    test "a group without a checked counter is not created or saved", %{
      conn: conn,
      scope: scope,
      device_uid: id,
      interface_uid: uid
    } do
      group = %{"id" => "traffic", "name" => "Traffic", "metrics" => ["ifInOctets"]}
      {:ok, _} = InterfaceSettings.upsert(id, uid, %{metric_groups: [group]}, scope: scope)

      for group_id <- ["", "traffic"], members <- [%{"ifInOctets" => "false"}, nil] do
        {:ok, view, _html} = live(conn, ~p"/devices/#{id}/interfaces/#{uid}")
        params = %{"id" => group_id, "name" => "Empty", "metrics" => members}
        assert render_submit(view, "save_group", %{"group" => params}) =~ "Choose at least one available counter."
        assert {:ok, %{metric_groups: [^group]}} = InterfaceSettings.get_by_interface(id, uid, scope: scope)
      end
    end

    test "can close group modal", %{
      conn: conn,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")

      # Open modal
      view
      |> element("button[phx-click=open_group_modal]")
      |> render_click()

      assert render(view) =~ "Create Chart Group"

      # Close modal
      view
      |> element("button[phx-click=close_group_modal]", "Cancel")
      |> render_click()

      # Modal should be closed
      refute render(view) =~ "Create Chart Group"
    end

    test "disconnected render skips metrics queries and gNMI enrichment for non-gNMI interface UIDs", %{
      conn: conn,
      scope: scope,
      device_uid: device_uid,
      interface_uid: interface_uid
    } do
      use_dead_render_recorder()

      {:ok, _} =
        InterfaceSettings.upsert(
          device_uid,
          interface_uid,
          %{metrics_enabled: true, metrics_selected: ["ifInOctets"]},
          scope: scope
        )

      resp = get(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")
      assert html_response(resp, 200) =~ "eth2"

      dead_queries = collect_recorded_srql()
      refute Enum.any?(dead_queries, &(&1 =~ "in:gnmi_metrics"))
      refute Enum.any?(dead_queries, &(&1 =~ "in:snmp_metrics"))
      refute Enum.any?(dead_queries, &(&1 =~ "in:timeseries_metrics"))

      {:ok, view, _html} = live(conn, ~p"/devices/#{device_uid}/interfaces/#{interface_uid}")
      _ = render_async(view)

      connected_queries = collect_recorded_srql()
      assert Enum.any?(connected_queries, &(&1 =~ "in:snmp_metrics"))
    end
  end
end

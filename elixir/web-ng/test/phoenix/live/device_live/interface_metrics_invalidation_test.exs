defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsInvalidationTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.AgentConfig.ConfigInvalidator
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceComponents
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsQueue
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceRuntime

  @moduletag :db_free

  @catalog [
    %{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10"},
    %{"name" => "ifOutOctets", "oid" => "1.3.6.1.2.1.2.2.1.16"}
  ]
  @shown [
    %{"interface_uid" => "if-1", "if_name" => "Gi0/1", "metrics_enabled" => false, "available_metrics" => @catalog}
  ]

  test "bulk enable of 51 interfaces invalidates SNMP config once" do
    parent = self()
    Process.put(:serviceradar_config_invalidation_mode, :async)
    sup = Module.concat(__MODULE__, TaskSupervisor)

    start_supervised!({Task.Supervisor, name: sup})

    start_supervised!(
      {ConfigInvalidator,
       name: ConfigInvalidator,
       task_supervisor: sup,
       debounce_ms: 1_000,
       cache: fn _type -> :ok end,
       push: fn type, scope -> send(parent, {:pushed, type, scope}) end,
       schedule: fn message, _delay ->
         send(parent, {:timer, message})
         make_ref()
       end}
    )

    id = "interface-metrics-invalidation-#{System.unique_integer([:positive])}"
    {:ok, _} = Application.ensure_all_started(:telemetry)

    :ok =
      :telemetry.attach(
        id,
        ConfigInvalidator.telemetry_event(),
        fn _event, measurements, metadata, _config ->
          send(parent, {:telemetry, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)

    rows = for n <- 1..51, do: {"if-#{n}", true, :snmp}

    count =
      InterfaceData.persist_metrics_rows(:scope, "device-01", rows, fn _scope, _device, _uid, enabled?, _source ->
        assert enabled?
        {:ok, :saved}
      end)

    assert count == 51
    _ = :sys.get_state(ConfigInvalidator)
    assert_received {:timer, {:fire, :snmp, ref}}
    refute_received {:timer, _message}
    send(ConfigInvalidator, {:fire, :snmp, ref})

    assert_receive {:pushed, :snmp, scope}
    assert scope == MapSet.new([{:device, "device-01"}])
    assert_receive {:telemetry, measurements, metadata}
    assert measurements.coalesced == 1
    assert measurements.duration >= 0
    assert metadata.status == :ok
    assert metadata.config_type == :snmp
    refute_receive {:pushed, _type, _scope}
  end

  test "a batch requests one SNMP refresh only when an SNMP row was saved" do
    Process.put(:serviceradar_config_invalidation_mode, :async)
    parent = self()

    start_supervised!(
      {ConfigInvalidator,
       name: ConfigInvalidator,
       cache: fn _type -> :ok end,
       push: fn _type, _scope -> :ok end,
       schedule: fn message, _delay ->
         send(parent, {:timer, message})
         make_ref()
       end}
    )

    save = fn rows, rejected ->
      count =
        InterfaceData.persist_metrics_rows(:scope, "device-02", rows, fn _scope, _device, uid, _enabled?, _source ->
          if uid in rejected, do: {:error, :source_changed}, else: {:ok, :saved}
        end)

      _ = :sys.get_state(ConfigInvalidator)
      count
    end

    charts = [{"if-1", true, :sysmon}, {"if-2", false, :sysmon}]
    mixed = charts ++ [{"if-3", true, :snmp}, {"if-4", false, :snmp}]

    assert save.(charts, []) == 2
    assert save.(mixed, ["if-3", "if-4"]) == 2
    refute_received {:timer, _message}

    assert save.(mixed, ["if-1", "if-3"]) == 2
    assert_received {:timer, {:fire, :snmp, _ref}}
    refute_received {:timer, _message}
  end

  test "enabling keeps a stored choice and never falls back to defaults after a failed lookup" do
    stored = &%{metrics_enabled: true, metrics_selected: &1, sysmon_metrics_selected: nil}

    for names <- [["ifInErrors"], ["ifInErrors", "network.packets_recv"]] do
      assert InterfaceData.enabled_attrs({:ok, stored.(names)}, :snmp) == {:ok, %{metrics_enabled: true}}
    end

    assert InterfaceData.enabled_attrs({:ok, stored.(["network.packets_recv"])}, :snmp) ==
             {:ok, %{metrics_enabled: true, metrics_selected: []}}

    assert InterfaceData.enabled_attrs({:ok, stored.(["ifInErrors", "network.packets_recv"])}, :sysmon) ==
             {:ok, %{sysmon_metrics_selected: ["network.packets_recv"]}}

    assert InterfaceData.enabled_attrs({:ok, nil}, :snmp) == {:ok, %{metrics_enabled: true, metrics_selected: []}}

    assert InterfaceData.enabled_attrs({:ok, nil}, :sysmon) ==
             {:ok, %{sysmon_metrics_selected: ["network.bytes_recv", "network.bytes_sent"]}}

    for source <- [:snmp, :sysmon] do
      assert InterfaceData.enabled_attrs({:error, :unavailable}, source) == {:error, :unavailable}
    end
  end

  test "a burst of interface metric toggles schedules one save" do
    {socket, timers} =
      Enum.reduce(1..51, {metrics_socket(), []}, fn n, {socket, timers} ->
        socket = InterfaceMetricsQueue.toggle(socket, "if-#{n}")
        {socket, [socket.assigns.interface_metrics_flush_timer | timers]}
      end)

    [current | cancelled] = timers

    assert socket.assigns.interface_metrics_busy
    assert map_size(socket.assigns.interface_metrics_pending) == 51
    assert Enum.all?(socket.assigns.network_interfaces, & &1["metrics_enabled"])
    assert is_integer(Process.read_timer(current))
    assert Enum.all?(cancelled, &(Process.read_timer(&1) == false))
    refute_received {:flush_interface_metrics, _token}, 0

    Process.cancel_timer(current)
  end

  test "discarding a burst restores the original enabled and disabled rows and cancels its save" do
    initial = metrics_socket()
    [first | rest] = initial.assigns.network_interfaces
    enabled = MapSet.new(["if-1"])

    queued =
      initial
      |> Phoenix.Component.assign(:network_interfaces, [%{first | "metrics_enabled" => true} | rest])
      |> Phoenix.Component.assign(:metrics_enabled_interfaces, enabled)
      |> InterfaceMetricsQueue.toggle("if-1")
      |> InterfaceMetricsQueue.toggle("if-2")

    assert queued.assigns.metrics_enabled_interfaces == MapSet.new(["if-2"])
    timer = queued.assigns.interface_metrics_flush_timer
    discarded = InterfaceMetricsQueue.discard(queued)
    refute Process.read_timer(timer)
    refute discarded.assigns.interface_metrics_flush_token
    refute discarded.assigns.interface_metrics_busy
    assert discarded.assigns.interface_metrics_pending == %{}
    assert discarded.assigns.metrics_enabled_interfaces == enabled
    assert [%{"metrics_enabled" => true}, %{"metrics_enabled" => false} | _] = discarded.assigns.network_interfaces
  end

  test "a toggle on an interface that is no longer listed is rejected" do
    socket = InterfaceMetricsQueue.toggle(metrics_socket(), "if-99")

    assert socket.assigns.flash["error"] =~ "Reload the page"
    assert socket.assigns.interface_metrics_pending == %{}
    assert is_nil(socket.assigns.interface_metrics_flush_timer)
  end

  test "a failed settings read shows metrics as unavailable and rejects every metric change until a reload" do
    stale = Enum.map(@shown, &Map.put(&1, "metrics_enabled", true))
    unread = InterfaceData.unread_interface_settings()
    rows = InterfaceData.apply_interface_settings(stale, unread.by_uid)
    assert InterfaceData.metrics_enabled_uids(rows) == MapSet.new()

    html = render_interfaces(false, rows)
    assert button_disabled?(html, "interface-metrics-toggle-if-1")
    assert html =~ "Interface settings could not be loaded"

    viewer_unread = false |> render_interfaces(rows, false) |> LazyHTML.from_fragment()
    refute Enum.any?(LazyHTML.query_by_id(viewer_unread, "interface-metrics-toggle-if-1"))
    refute Enum.any?(LazyHTML.query(viewer_unread, "button[phx-click=toggle_interface_metrics]"))
    assert Enum.any?(LazyHTML.query_by_id(viewer_unread, "interface-metrics-unavailable-if-1"))

    assert Enum.any?(
             LazyHTML.query(
               viewer_unread,
               ~s(#interface-metrics-unavailable-if-1 [title*="Interface settings could not be loaded"])
             )
           )

    refute Enum.any?(LazyHTML.query(viewer_unread, ~s([title="Metrics collection enabled"])))

    socket = Phoenix.Component.assign(metrics_socket(), :network_interfaces, rows)
    socket = Phoenix.Component.assign(socket, :favorited_interfaces, MapSet.new(["if-1"]))

    rejected = InterfaceMetricsQueue.toggle(socket, "if-1")
    assert rejected.assigns.flash["error"] =~ "Interface settings could not be loaded"
    assert rejected.assigns.interface_metrics_pending == %{}

    reloaded = InterfaceData.apply_interface_settings(rows, %{})
    refute button_disabled?(render_interfaces(false, reloaded), "interface-metrics-toggle-if-1")

    viewer_disabled = false |> render_interfaces(reloaded, false) |> LazyHTML.from_fragment()
    refute Enum.any?(LazyHTML.query_by_id(viewer_disabled, "interface-metrics-toggle-if-1"))
    refute Enum.any?(LazyHTML.query_by_id(viewer_disabled, "interface-metrics-unavailable-if-1"))
    refute Enum.any?(LazyHTML.query(viewer_disabled, ~s([title*="Interface settings could not be loaded"])))
    refute Enum.any?(LazyHTML.query(viewer_disabled, ~s([title="Metrics collection enabled"])))

    socket = Phoenix.Component.assign(socket, :network_interfaces, reloaded)
    toggled = InterfaceMetricsQueue.toggle(socket, "if-1")
    assert toggled.assigns.interface_metrics_pending == %{"if-1" => {true, :snmp}}
    Process.cancel_timer(toggled.assigns.interface_metrics_flush_timer)
  end

  test "unread settings preserve discovery guidance for editors and unavailable status for viewers" do
    [row] = InterfaceData.apply_interface_settings([%{"interface_uid" => "if-1", "available_metrics" => []}], :unread)
    writer = false |> render_interfaces([row]) |> LazyHTML.from_fragment()
    viewer = false |> render_interfaces([row], false) |> LazyHTML.from_fragment()
    assert Enum.any?(LazyHTML.query_by_id(writer, "interface-metrics-undiscovered-if-1"))
    refute Enum.any?(LazyHTML.query_by_id(writer, "interface-metrics-unavailable-if-1"))
    assert Enum.any?(LazyHTML.query_by_id(viewer, "interface-metrics-unavailable-if-1"))
    refute Enum.any?(LazyHTML.query_by_id(viewer, "interface-metrics-undiscovered-if-1"))

    for page <- [writer, viewer] do
      refute Enum.any?(LazyHTML.query(page, "button[phx-click=toggle_interface_metrics]"))
    end
  end

  test "a port without discovered counters offers guidance, and collection only where a save can succeed" do
    host = %{"if_index" => 3, "metadata" => %{"source" => "sysmon"}}
    inferred = %{"if_index" => 4, "inferred_from_metrics" => true}

    for {row, on?, offered?} <- [
          {%{"available_metrics" => @catalog}, false, true},
          {%{"available_metrics" => Enum.map(@catalog, &Jason.encode!/1)}, false, true},
          {host, false, true},
          {host, true, true},
          {%{"available_metrics" => []}, false, false},
          {%{"available_metrics" => [%{"name" => "ifInErrors"}]}, false, false},
          {%{"available_metrics" => []}, true, true},
          {inferred, false, false},
          {inferred, true, false}
        ] do
      row = Map.merge(%{"interface_uid" => "if-1", "metrics_enabled" => on?}, row)
      html = false |> render_interfaces([row]) |> LazyHTML.from_fragment()
      shown? = &(html |> LazyHTML.query_by_id(&1 <> "-if-1") |> Enum.any?())

      assert {row, shown?.("interface-metrics-toggle")} == {row, offered?}
      assert {row, shown?.("interface-metrics-undiscovered")} == {row, not offered?}
      assert html |> LazyHTML.query("[phx-click=toggle_interface_favorite]") |> Enum.any?()

      enabled = if on?, do: MapSet.new(["if-1"]), else: MapSet.new()

      socket =
        Phoenix.Component.assign(metrics_socket(), network_interfaces: [row], metrics_enabled_interfaces: enabled)

      toggled = InterfaceMetricsQueue.toggle(socket, "if-1")
      assert {row, Map.has_key?(toggled.assigns.interface_metrics_pending, "if-1")} == {row, offered?}

      if offered?,
        do: Process.cancel_timer(toggled.assigns.interface_metrics_flush_timer),
        else: assert(toggled.assigns.flash["error"] =~ "run interface discovery")
    end
  end

  test "a bulk change covers rows it can enable, and undiscovered rows only to turn them off" do
    row = fn uid, attrs -> Map.merge(%{"interface_uid" => uid, "if_index" => 5}, attrs) end

    rows = [
      row.("discovered", %{"available_metrics" => @catalog}),
      row.("host", %{"metadata" => %{"source" => "sysmon"}}),
      row.("never-on", %{"available_metrics" => []}),
      row.("off", %{"available_metrics" => [], "metrics_enabled" => false}),
      row.("on", %{"available_metrics" => [], "metrics_enabled" => true})
    ]

    assert InterfaceData.metrics_editable_uids(rows, true) == MapSet.new(["discovered", "host"])
    assert InterfaceData.metrics_editable_uids(rows, false) == MapSet.new(["discovered", "host", "on"])
  end

  test "read-only users see collection status without the row or favorites actions" do
    enabled = Map.merge(hd(@shown), %{"interface_uid" => "if-2", "metrics_enabled" => true})
    rows = [hd(@shown), enabled]
    viewer = false |> render_interfaces(rows, false) |> LazyHTML.from_fragment()
    editor = false |> render_interfaces(rows, true) |> LazyHTML.from_fragment()

    for id <- ~w(interface-metrics-toggle-if-1 interface-metrics-toggle-if-2 enable-favorited-interface-metrics) do
      refute Enum.any?(LazyHTML.query_by_id(viewer, id))
      assert Enum.any?(LazyHTML.query_by_id(editor, id))
    end

    assert Enum.any?(LazyHTML.query(viewer, ~s([title="Metrics collection enabled"])))
  end

  test "a viewer cannot queue a metric change or enable collection for favorites" do
    socket =
      Phoenix.Component.assign(metrics_socket(),
        current_scope: %Scope{permissions: MapSet.new(["devices.view"])},
        favorited_interfaces: MapSet.new(["if-1"])
      )

    for enabled <- [MapSet.new(), MapSet.new(["if-1"])] do
      current = Phoenix.Component.assign(socket, :metrics_enabled_interfaces, enabled)
      rejected = InterfaceRuntime.toggle_metrics(current, "if-1", :unused)
      assert rejected.assigns.flash["error"] =~ "permission"
      assert rejected.assigns.metrics_enabled_interfaces == enabled
      assert rejected.assigns.interface_metrics_pending == %{}
      refute rejected.assigns.interface_metrics_busy
      assert is_nil(rejected.assigns.interface_metrics_flush_timer)
    end

    rejected = InterfaceRuntime.enable_favorited_metrics(socket, :unused)
    assert rejected.assigns.flash["error"] =~ "permission"
    refute rejected.assigns.flash["info"]

    unread_rows = InterfaceData.apply_interface_settings(socket.assigns.network_interfaces, :unread)
    unread_socket = Phoenix.Component.assign(socket, :network_interfaces, unread_rows)

    for rejected <- [
          InterfaceRuntime.toggle_metrics(unread_socket, "if-1", :unused),
          InterfaceRuntime.apply_bulk_edit(unread_socket, %{"action" => "enable_metrics"}, :unused),
          InterfaceRuntime.enable_favorited_metrics(unread_socket, :unused)
        ] do
      assert rejected.assigns.flash["error"] =~ "permission"
      assert rejected.assigns.interface_metrics_pending == %{}
    end
  end

  test "metric controls stay disabled while a save is in flight" do
    html = render_interfaces(true)

    assert html =~ ~s(id="interface-metrics-toggle-if-1")
    assert html =~ ~s(phx-disable-with="Saving...")
    assert button_disabled?(html, "interface-metrics-toggle-if-1")
    assert button_disabled?(html, "enable-favorited-interface-metrics")

    idle = render_interfaces(false)
    refute button_disabled?(idle, "interface-metrics-toggle-if-1")
    refute button_disabled?(idle, "enable-favorited-interface-metrics")
  end

  defp button_disabled?(html, id) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query_by_id(id)
    |> LazyHTML.attribute("disabled") != []
  end

  defp render_interfaces(busy?, interfaces \\ @shown, can_edit \\ true) do
    render_component(&InterfaceComponents.interfaces_tab_content/1,
      can_edit: can_edit,
      interfaces: interfaces,
      selected_interfaces: MapSet.new(),
      favorited_interfaces: MapSet.new(["if-1"]),
      device_uid: "device-01",
      timezone: "Etc/UTC",
      interface_metrics: %{
        favorited_count: 1,
        has_favorited: true,
        error: nil,
        panels: [],
        action: :enable_favorited_metrics,
        message: "Collection is off for favorited interfaces."
      },
      interface_metrics_busy: busy?
    )
  end

  defp metrics_socket do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        current_scope: %Scope{permissions: MapSet.new(["devices.update"])},
        flash: %{},
        metrics_enabled_interfaces: MapSet.new(),
        interface_metrics_pending: %{},
        interface_metrics_busy: false,
        interface_metrics_flush_token: nil,
        interface_metrics_flush_timer: nil,
        network_interfaces:
          for n <- 1..51 do
            %{hd(@shown) | "interface_uid" => "if-#{n}", "if_name" => "Gi0/#{n}"}
          end
      }
    }
  end
end

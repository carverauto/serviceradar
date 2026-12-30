defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntimeTest do
  use ExUnit.Case, async: true

  import ServiceRadarWebNG.TestSupport.DeviceTabRuntimeHelpers

  alias ServiceRadarWebNG.TestSupport.DeviceTabRuntimeHelpers
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime

  @moduletag :db_free
  @device_uid device_uid()
  @other_device_uid "sr:host-bravo"

  describe "lazy availability refresh" do
    test "other tabs and disconnected renders do not query availability" do
      socket = availability_socket()

      for tab <- ~w(interfaces flows logs sysmon) do
        assert DeviceTabRuntime.maybe_reload_availability_for_active_tab(
                 socket,
                 tab,
                 @device_uid,
                 DeviceTabRuntimeHelpers
               ) == socket
      end

      assert DeviceTabRuntime.maybe_reload_availability_for_active_tab(
               %{socket | transport_pid: nil},
               "details",
               @device_uid,
               DeviceTabRuntimeHelpers
             ) == %{socket | transport_pid: nil}

      refute_receive {:availability_query, _task, _query}
    end

    test "opening Details combines both probe queries into one availability result" do
      pending =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(
          availability_socket(),
          "details",
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      request_ref = pending.assigns.availability_request_ref
      key = {:device_availability, @device_uid, request_ref}
      queries = finish_probe_queries()
      refute Enum.any?(queries, &(&1 =~ "agent_id:"))
      assert_receive {:phoenix, :async_result, {:start, {_async_ref, nil, ^key, {:ok, availability}}}}

      completed = DeviceTabRuntime.finish_availability_refresh(pending, @device_uid, request_ref, {:ok, availability})
      assert availability.source == :probe
      assert completed.assigns.availability == availability
      assert is_nil(completed.assigns.availability_request_ref)
    end

    # Before convergence the timeline is probe history. A device's current state is
    # never painted across the window: with no probe samples every bucket is unknown.
    test "probe history without samples stays unknown whatever the canonical state is" do
      for state <- [:unavailable, :available, :unknown] do
        socket =
          Phoenix.Component.assign(availability_socket(), :merged_availability_loader, fn ->
            %{state: state, changed_at: ~U[2000-01-01 00:00:00Z]}
          end)

        pending =
          DeviceTabRuntime.maybe_reload_availability_for_active_tab(
            socket,
            "details",
            @device_uid,
            DeviceTabRuntimeHelpers
          )

        request_ref = pending.assigns.availability_request_ref
        finish_probe_queries()

        assert_receive {:phoenix, :async_result,
                        {:start,
                         {_async_ref, nil, {:device_availability, @device_uid, ^request_ref}, {:ok, availability}}}}

        assert availability.source == :probe
        assert is_nil(availability.uptime_pct)
        assert availability.unknown_checks == availability.bucket_count
      end
    end

    test "after convergence the timeline reads the device's merged availability history" do
      socket =
        Phoenix.Component.assign(availability_socket(true), :merged_availability_loader, fn ->
          %{state: :available, changed_at: ~U[2000-01-01 00:00:00Z]}
        end)

      pending =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(
          socket,
          "details",
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      assert_receive {:availability_query, task, query}
      assert query =~ "in:device_availability_history"
      assert query =~ ~s(uid:"#{@device_uid}")
      request_ref = pending.assigns.availability_request_ref
      send(task, :finish)

      key = {:device_availability, @device_uid, request_ref}
      assert_receive {:phoenix, :async_result, {:start, {_async_ref, nil, ^key, {:ok, availability}}}}

      # Available since long before the window, so every bucket is online.
      assert availability.source == :merged
      assert availability.uptime_pct == 100.0
      assert availability.online_checks == availability.bucket_count
    end

    # A refresh runs before the details batch replaces the summary the page holds, so the
    # timeline reads the decision current when its history is read, as the badge will.
    test "a refresh paints the device's current decision, not the summary the page still holds" do
      socket =
        true
        |> availability_socket()
        |> Phoenix.Component.assign(:merged_availability, %{
          state: :available,
          changed_at: ~U[2000-01-01 00:00:00Z]
        })
        |> Phoenix.Component.assign(:merged_availability_loader, fn ->
          %{state: :unavailable, changed_at: ~U[2000-01-02 00:00:00Z]}
        end)

      pending =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(socket, "details", @device_uid, DeviceTabRuntimeHelpers)

      assert_receive {:availability_query, task, _query}
      request_ref = pending.assigns.availability_request_ref
      send(task, :finish)

      key = {:device_availability, @device_uid, request_ref}
      assert_receive {:phoenix, :async_result, {:start, {_async_ref, nil, ^key, {:ok, availability}}}}

      assert availability.offline_checks == availability.bucket_count
      assert availability.uptime_pct == 0.0
    end

    # A load already in flight may have read the history before the stored rows existed.
    test "history stored during an in-flight timeline load runs exactly one more load after it" do
      socket = Phoenix.Component.assign(availability_socket(), :active_tab, "details")

      first = DeviceTabRuntime.reload_availability(socket, @device_uid, DeviceTabRuntimeHelpers)
      first_scans = collect_availability_queries(2)
      first_ref = first.assigns.availability_request_ref

      noticed = DeviceTabRuntime.reload_availability(first, @device_uid, DeviceTabRuntimeHelpers)
      assert noticed.assigns.availability_request_ref == first_ref
      refute_received {:availability_query, _task, _query}

      Enum.each(first_scans, fn {task, _query} -> send(task, :finish) end)

      key = {:device_availability, @device_uid, first_ref}
      assert_receive {:phoenix, :async_result, {:start, {_async_ref, nil, ^key, result}}}

      second =
        noticed
        |> DeviceTabRuntime.finish_availability_refresh(@device_uid, first_ref, result)
        |> DeviceTabRuntime.run_pending_availability_reload(DeviceTabRuntimeHelpers)

      second_scans = collect_availability_queries(2)
      assert is_reference(second.assigns.availability_request_ref)
      refute second.assigns.availability_request_ref == first_ref

      assert DeviceTabRuntime.run_pending_availability_reload(second, DeviceTabRuntimeHelpers) == second
      refute_received {:availability_query, _task, _query}

      Enum.each(second_scans, fn {task, _query} -> send(task, :finish) end)
    end

    test "a source change cancels the old scan and starts one for the selected agent" do
      pending =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(
          availability_socket(),
          "details",
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      old_scans = collect_availability_queries(2)
      monitors = Enum.map(old_scans, fn {task, _query} -> {task, monitor_query!(task)} end)
      old_ref = pending.assigns.availability_request_ref

      changed = DeviceTabRuntime.availability_source_updated(pending, "agent-north")

      assert DeviceTabRuntime.finish_availability_refresh(
               changed,
               @device_uid,
               old_ref,
               {:ok, %{uptime_pct: 0}}
             ) == changed

      restarted =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(
          changed,
          "details",
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      for {old_task, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^old_task, {:shutdown, :cancel}}
      end

      new_scans = collect_availability_queries(2)

      for {_new_task, query} <- new_scans do
        assert query =~ ~s(agent_id:"agent-north")
        refute query =~ "agent-original"
      end

      assert is_nil(restarted.assigns.availability)
      refute restarted.assigns.availability_request_ref == old_ref

      assert DeviceTabRuntime.finish_availability_refresh(
               restarted,
               @device_uid,
               old_ref,
               {:ok, %{uptime_pct: 0}}
             ) == restarted

      Enum.each(new_scans, fn {new_task, _query} -> send(new_task, :finish) end)
    end

    test "explicit source invalidation cancels pending work before navigation reloads the device" do
      pending =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(
          availability_socket(),
          "details",
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      scans = collect_availability_queries(2)
      monitors = Enum.map(scans, fn {task, _query} -> {task, monitor_query!(task)} end)
      ref = pending.assigns.availability_request_ref
      invalidated = DeviceTabRuntime.availability_source_updated(pending, "agent-north")

      for {task, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^task, {:shutdown, :cancel}}
      end

      assert is_nil(invalidated.assigns.availability)
      assert is_nil(invalidated.assigns.availability_request_ref)
      assert invalidated.assigns.device_row["availability_source_agent_id"] == "agent-north"

      assert DeviceTabRuntime.finish_availability_refresh(
               invalidated,
               @device_uid,
               ref,
               {:ok, %{uptime_pct: 0}}
             ) == invalidated
    end

    test "source changes update the displayed results row together with the query source" do
      row = %{
        "uid" => @device_uid,
        "hostname" => "host01.example.com",
        availability_source_agent_id: "agent-original",
        availability_source_profile_id: "invented-profile"
      }

      other = %{"uid" => @other_device_uid, "availability_source_agent_id" => "agent-unrelated"}
      socket = Phoenix.Component.assign(availability_socket(), device_row: row, results: [row, other])

      for agent_id <- ["agent-north", nil] do
        updated = DeviceTabRuntime.availability_source_updated(socket, agent_id)
        [displayed, untouched] = updated.assigns.results
        assert displayed == updated.assigns.device_row
        assert displayed["availability_source_agent_id"] == agent_id
        assert is_nil(displayed["availability_source_profile_id"])
        refute Map.has_key?(displayed, :availability_source_agent_id)
        refute Map.has_key?(displayed, :availability_source_profile_id)
        assert displayed["hostname"] == "host01.example.com"
        assert untouched == other
      end
    end

    test "clearing the selected source removes stale atom keys and reloads fallback policy" do
      socket =
        Phoenix.Component.assign(availability_socket(), :device_row, %{
          "hostname" => "host01.example.com",
          availability_source_agent_id: "agent-north",
          availability_source_profile_id: "invented-profile"
        })

      cleared = DeviceTabRuntime.availability_source_updated(socket, nil)
      assert is_nil(cleared.assigns.device_row["availability_source_agent_id"])
      assert is_nil(cleared.assigns.device_row["availability_source_profile_id"])
      refute Map.has_key?(cleared.assigns.device_row, :availability_source_agent_id)
      assert cleared.assigns.device_row["hostname"] == "host01.example.com"

      pending =
        DeviceTabRuntime.maybe_reload_availability_for_active_tab(
          cleared,
          "details",
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      for query <- finish_probe_queries() do
        assert query =~ "agg:max"
        refute query =~ "agent_id:"
      end

      assert pending.assigns.availability_request_source == {@device_uid, nil}
    end
  end

  describe "interface metrics refresh lifecycle" do
    test "background refresh keeps an in-flight scan and its already rendered charts" do
      socket = metrics_socket(%{panels: [:existing]})

      pending =
        DeviceTabRuntime.begin_interface_metrics_refresh(
          socket,
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      assert_receive {:interface_query, task, _query}
      refute pending.assigns.interface_metrics_loading

      assert DeviceTabRuntime.begin_interface_metrics_refresh(
               pending,
               @device_uid,
               DeviceTabRuntimeHelpers
             ) == pending

      refute_receive {:interface_query, _task, _query}
      send(task, :finish)
    end

    test "a settings change cancels the old scan and starts one with the new selection" do
      pending =
        DeviceTabRuntime.begin_interface_metrics_refresh(
          metrics_socket(),
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      assert_receive {:interface_query, old_task, old_query}
      assert old_query =~ "ifHCInOctets"
      monitor = monitor_query!(old_task)
      old_ref = pending.assigns.interface_metrics_request_ref

      [interface] = pending.assigns.network_interfaces

      changed =
        Phoenix.Component.assign(pending, :network_interfaces, [
          Map.put(interface, "metrics_selected", ["ifHCOutOctets"])
        ])

      restarted =
        DeviceTabRuntime.begin_interface_metrics_refresh(
          changed,
          @device_uid,
          DeviceTabRuntimeHelpers,
          force: true
        )

      assert_receive {:DOWN, ^monitor, :process, ^old_task, {:shutdown, :cancel}}
      assert_receive {:interface_query, new_task, new_query}
      assert new_query =~ "ifHCOutOctets"
      refute new_query =~ "ifHCInOctets"
      refute restarted.assigns.interface_metrics_request_ref == old_ref

      assert DeviceTabRuntime.finish_interface_metrics_refresh(
               restarted,
               @device_uid,
               old_ref,
               %{
                 panels: [:stale]
               }
             ) == restarted

      send(new_task, :finish)
    end

    test "accepted completion clears the guard so the next refresh can run" do
      pending =
        DeviceTabRuntime.begin_interface_metrics_refresh(
          metrics_socket(),
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      assert_receive {:interface_query, task, _query}
      request_ref = pending.assigns.interface_metrics_request_ref
      send(task, :finish)

      assert DeviceTabRuntime.finish_interface_metrics_refresh(
               pending,
               @other_device_uid,
               request_ref,
               %{
                 panels: [:wrong_device]
               }
             ) == pending

      completed =
        DeviceTabRuntime.finish_interface_metrics_refresh(
          pending,
          @device_uid,
          request_ref,
          %{
            panels: [:fresh]
          }
        )

      assert completed.assigns.interface_metrics == %{panels: [:fresh]}
      refute completed.assigns.interface_metrics_loading
      assert is_nil(completed.assigns.interface_metrics_request_ref)

      restarted =
        DeviceTabRuntime.begin_interface_metrics_refresh(
          completed,
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      assert_receive {:interface_query, new_task, _query}
      refute restarted.assigns.interface_metrics_request_ref == request_ref
      send(new_task, :finish)
    end

    test "disconnected render does not start a scan" do
      socket = %{metrics_socket() | transport_pid: nil}

      assert DeviceTabRuntime.begin_interface_metrics_refresh(
               socket,
               @device_uid,
               DeviceTabRuntimeHelpers
             ) == socket

      refute_receive {:interface_query, _task, _query}
    end

    test "leaving and returning to cached Interfaces tab cancels and restarts gNMI live refresh" do
      gnmi_iface = %{
        "interface_uid" => "ifindex:32768",
        "if_index" => 32_768,
        "if_name" => "ethernet-1/1",
        "gnmi_available" => true
      }

      socket =
        %{panels: [:existing], has_gnmi: true}
        |> metrics_socket()
        |> Phoenix.Component.assign(
          active_tab: "interfaces",
          interfaces_loading: false,
          flows_loading: false,
          logs_loading: false,
          snmp_traps_loading: false,
          favorited_interfaces: MapSet.new(),
          metrics_enabled_interfaces: MapSet.new(["ifindex:32768"]),
          network_interfaces: [gnmi_iface],
          gnmi_metrics_refresh_timer: nil
        )
        |> DeviceTabRuntime.schedule_gnmi_live_refresh()

      initial_timer = socket.assigns.gnmi_metrics_refresh_timer
      assert is_reference(initial_timer)

      left =
        DeviceTabRuntime.reload_for_active_tab(
          socket,
          "events",
          @device_uid,
          nil,
          DeviceTabRuntimeHelpers,
          []
        )

      assert is_nil(left.assigns.gnmi_metrics_refresh_timer)
      refute Process.read_timer(initial_timer)

      # Returning to cached Interfaces tab starts a refresh without reloading inventory.
      returned =
        left
        |> Phoenix.Component.assign(:active_tab, "events")
        |> DeviceTabRuntime.reload_for_active_tab(
          "interfaces",
          @device_uid,
          nil,
          DeviceTabRuntimeHelpers,
          []
        )
        |> Phoenix.Component.assign(:active_tab, "interfaces")

      request_ref = returned.assigns.interface_metrics_request_ref
      assert is_reference(request_ref)

      for _ <- 1..5 do
        assert_receive {:interface_query, task, _query}
        send(task, :finish)
      end

      completed =
        DeviceTabRuntime.finish_interface_metrics_refresh(
          returned,
          @device_uid,
          request_ref,
          %{panels: [:refreshed], has_gnmi: true}
        )

      rearmed_timer = completed.assigns.gnmi_metrics_refresh_timer
      assert is_reference(rearmed_timer)
      Process.cancel_timer(rearmed_timer)
    end

    test "unstarred gNMI port with SNMP-only favorites does not arm a 10s live timer" do
      gnmi_iface = %{
        "interface_uid" => "ifindex:1",
        "if_index" => 1,
        "if_name" => "ethernet-1/1",
        "gnmi_available" => true
      }

      snmp_iface = %{
        "interface_uid" => "ifindex:2",
        "if_index" => 2,
        "if_name" => "ethernet-1/2",
        "metrics_selected" => ["ifHCInOctets"]
      }

      socket =
        Phoenix.Component.assign(metrics_socket(),
          active_tab: "interfaces",
          favorited_interfaces: MapSet.new(["ifindex:2"]),
          metrics_enabled_interfaces: MapSet.new(["ifindex:2"]),
          network_interfaces: [gnmi_iface, snmp_iface],
          interface_metrics_time_range: "last_15m",
          gnmi_metrics_refresh_timer: nil
        )

      scheduled = DeviceTabRuntime.schedule_gnmi_live_refresh(socket)
      assert is_nil(scheduled.assigns.gnmi_metrics_refresh_timer)

      started =
        DeviceTabRuntime.begin_interface_metrics_refresh(
          socket,
          @device_uid,
          DeviceTabRuntimeHelpers
        )

      assert_receive {:interface_query, task, query}
      assert query =~ "in:snmp_metrics"
      assert query =~ "time:last_24h"
      send(task, :finish)
      assert is_reference(started.assigns.interface_metrics_request_ref)
    end
  end

  describe "tab_content_loading?/3" do
    test "shows the first-load spinner when details are still arriving and no rows exist" do
      assert DeviceTabRuntime.tab_content_loading?(false, true, [])
    end

    test "keeps already-loaded rows visible during a same-device details refresh" do
      refute DeviceTabRuntime.tab_content_loading?(false, true, [%{"if_name" => "eth0"}])
    end

    test "still honors the tab's own loading flag" do
      assert DeviceTabRuntime.tab_content_loading?(true, false, [%{"if_name" => "eth0"}])
    end
  end

  describe "reload_interfaces?/1" do
    test "reloads only when the tab is idle and empty" do
      assert DeviceTabRuntime.reload_interfaces?(%{
               interfaces_loading: false,
               network_interfaces: []
             })
    end

    test "does not wipe a table that already has rows" do
      refute DeviceTabRuntime.reload_interfaces?(%{
               interfaces_loading: false,
               network_interfaces: [%{"if_name" => "eth0"}]
             })
    end

    test "does not start a second load while one is in flight" do
      refute DeviceTabRuntime.reload_interfaces?(%{
               interfaces_loading: true,
               network_interfaces: []
             })
    end
  end

  # The queries run concurrently, so either probe can reach the stub first.
  defp finish_probe_queries do
    queries =
      for {task, query} <- collect_availability_queries(2) do
        send(task, :finish)
        query
      end

    assert Enum.any?(queries, &(&1 =~ "metric_name:icmp_available"))
    assert Enum.any?(queries, &(&1 =~ "metric_name:sweep.host.available"))
    queries
  end
end

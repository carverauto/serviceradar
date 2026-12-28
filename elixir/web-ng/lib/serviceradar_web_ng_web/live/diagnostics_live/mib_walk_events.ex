defmodule ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkEvents do
  @moduledoc """
  Event, polling, and PubSub orchestration for the embedded SNMP Walk workspace
  inside `ServiceRadarWebNGWeb.DiagnosticsLive.Mibs`.

  Delegates all RBAC, credential resolution, validation, and OID translation to
  the shared `ServiceRadar.SNMP.Walk` domain service.
  """

  import Phoenix.Component, only: [assign: 3]

  alias ServiceRadar.AgentCommands.PubSub, as: AgentCommandPubSub
  alias ServiceRadar.SNMP.Walk
  alias ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkPanel

  @terminal_statuses ~w(completed failed expired canceled offline)
  @poll_interval_ms 750

  def dispatch_event(event, params, socket) do
    case event do
      "toggle_walk_panel" -> toggle_panel(socket)
      "walk_search_devices" -> search_devices(socket, params["query"])
      "walk_select_device" -> select_device(socket, params["uid"])
      "walk_clear_device" -> clear_device(socket)
      "walk_update_form" -> update_form(socket, params)
      "walk_set_oid" -> set_oid(socket, params["oid"])
      "walk_run" -> run_walk(socket, params)
      "walk_filter_results" -> filter_results(socket, params["filter"])
      "walk_toggle_raw_oids" -> toggle_raw_oids(socket)
      _ -> socket
    end
  end

  def toggle_panel(socket) do
    if socket.assigns.walk.open? do
      assign(socket, :walk, %{socket.assigns.walk | open?: false})
    else
      open_panel(socket)
    end
  end

  def open_panel(socket) do
    walk = socket.assigns.walk

    root_oid =
      if is_binary(socket.assigns.selected_oid) and socket.assigns.selected_oid != "" do
        socket.assigns.selected_oid
      else
        walk.root_oid
      end

    needs_load? = is_nil(walk.selected_device) and walk.devices == []

    if needs_load? do
      send(self(), {:load_walk_devices, walk.device_query})
    end

    walk = %{
      walk
      | open?: true,
        root_oid: root_oid,
        loading_devices?: needs_load?
    }

    assign(socket, :walk, walk)
  end

  def finish_loading_devices(socket, query) do
    walk = socket.assigns.walk
    normalized_query = query || ""

    if walk.device_query == normalized_query do
      devices = load_devices(socket.assigns.current_scope, normalized_query)
      assign(socket, :walk, %{walk | devices: devices, loading_devices?: false})
    else
      socket
    end
  end

  def preselect_device(socket, device_uid) when is_binary(device_uid) do
    trimmed = String.trim(device_uid)

    if trimmed == "" do
      socket
    else
      case walk_module().get_walkable_device(socket.assigns.current_scope, trimmed) do
        {:ok, %{} = device} ->
          walk = socket.assigns.walk

          assign(socket, :walk, %{
            walk
            | selected_device: device,
              error: nil,
              error_code: nil
          })

        _ ->
          socket
      end
    end
  end

  def preselect_device(socket, _device_uid), do: socket

  def sync_selected_oid(socket, oid) when is_binary(oid) and oid != "" do
    walk = socket.assigns.walk

    if walk.open? and walk.status != :running do
      assign(socket, :walk, %{walk | root_oid: String.trim_leading(oid, ".")})
    else
      socket
    end
  end

  def sync_selected_oid(socket, _oid), do: socket

  def search_devices(socket, query) do
    trimmed = String.trim(query || "")
    devices = load_devices(socket.assigns.current_scope, trimmed)
    walk = %{socket.assigns.walk | device_query: trimmed, devices: devices, loading_devices?: false}
    assign(socket, :walk, walk)
  end

  def select_device(socket, uid) do
    walk = socket.assigns.walk
    device = Enum.find(walk.devices, &(&1.uid == uid))

    walk = %{
      walk
      | selected_device: device,
        error: nil,
        error_code: nil
    }

    assign(socket, :walk, walk)
  end

  def clear_device(socket) do
    walk = socket.assigns.walk
    send(self(), {:load_walk_devices, walk.device_query})

    walk = %{
      walk
      | selected_device: nil,
        loading_devices?: true,
        error: nil,
        error_code: nil
    }

    assign(socket, :walk, walk)
  end

  def update_form(socket, params) do
    walk = socket.assigns.walk

    walk = %{
      walk
      | root_oid: Map.get(params, "root_oid", walk.root_oid),
        max_varbinds: parse_int(params["max_varbinds"], walk.max_varbinds),
        timeout_seconds: parse_int(params["timeout_seconds"], walk.timeout_seconds)
    }

    assign(socket, :walk, walk)
  end

  def set_oid(socket, oid) do
    normalized = oid |> to_string() |> String.trim() |> String.trim_leading(".")
    walk = %{socket.assigns.walk | root_oid: normalized, error: nil, error_code: nil}
    assign(socket, :walk, walk)
  end

  def run_walk(socket, params) do
    walk = socket.assigns.walk
    device = walk.selected_device

    if is_nil(device) do
      assign(socket, :walk, %{walk | error: "Select a target device first.", error_code: :missing_device_uid})
    else
      root_oid = Map.get(params, "root_oid", walk.root_oid)
      max_varbinds = parse_int(params["max_varbinds"], walk.max_varbinds)
      timeout_seconds = parse_int(params["timeout_seconds"], walk.timeout_seconds)

      request = %{
        "device_uid" => device.uid,
        "oid" => root_oid,
        "max_varbinds" => max_varbinds,
        "timeout_seconds" => timeout_seconds
      }

      case walk_module().start_walk(socket.assigns.current_scope, request) do
        {:ok, started} ->
          command_id = started.command_id
          maybe_subscribe(command_id)
          schedule_poll(command_id)

          updated = %{
            walk
            | root_oid: started.root_oid,
              max_varbinds: started.max_varbinds,
              timeout_seconds: started.timeout_seconds,
              status: :running,
              command_id: command_id,
              started_at_ms: System.monotonic_time(:millisecond),
              elapsed_ms: 0,
              result: nil,
              error: nil,
              error_code: nil
          }

          assign(socket, :walk, updated)

        {:error, reason} ->
          assign(socket, :walk, %{
            walk
            | status: :error,
              error: format_error(reason),
              error_code: error_code(reason)
          })
      end
    end
  end

  def poll_command(socket, command_id) do
    walk = socket.assigns.walk

    if walk.status == :running and walk.command_id == command_id do
      elapsed_ms = elapsed_since(walk.started_at_ms)

      case walk_module().get_walk(socket.assigns.current_scope, command_id) do
        {:ok, %{status: "completed"} = result} ->
          assign(socket, :walk, %{
            walk
            | status: :completed,
              elapsed_ms: elapsed_ms,
              result: result,
              error: nil,
              error_code: nil
          })

        {:ok, %{status: status} = result} when status in @terminal_statuses ->
          assign(socket, :walk, %{
            walk
            | status: :error,
              elapsed_ms: elapsed_ms,
              result: nil,
              error: result.error || "SNMP walk #{status}.",
              error_code: String.to_existing_atom(status)
          })

        {:ok, _in_progress} ->
          schedule_poll(command_id)
          assign(socket, :walk, %{walk | elapsed_ms: elapsed_ms})

        {:error, reason} ->
          assign(socket, :walk, %{
            walk
            | status: :error,
              elapsed_ms: elapsed_ms,
              error: format_error(reason),
              error_code: error_code(reason)
          })
      end
    else
      socket
    end
  end

  def handle_command_result(socket, msg) do
    command_id = to_string(Map.get(msg, :command_id) || Map.get(msg, "command_id") || "")
    poll_command(socket, command_id)
  end

  def filter_results(socket, filter) do
    assign(socket, :walk, %{socket.assigns.walk | filter: filter || ""})
  end

  def toggle_raw_oids(socket) do
    walk = socket.assigns.walk
    assign(socket, :walk, %{walk | show_raw_oids: not walk.show_raw_oids})
  end

  def initial_state, do: MibWalkPanel.initial_state()

  defp load_devices(scope, query) do
    case walk_module().list_walkable_devices(scope, query, limit: 25) do
      {:ok, devices} -> devices
      {:error, _} -> []
    end
  end

  defp maybe_subscribe(command_id) do
    if is_pid(Process.whereis(ServiceRadar.PubSub)) do
      _ = AgentCommandPubSub.subscribe(command_id)
    end
  end

  defp schedule_poll(command_id) do
    Process.send_after(self(), {:poll_snmp_walk, command_id}, @poll_interval_ms)
  end

  defp elapsed_since(nil), do: 0
  defp elapsed_since(started_ms), do: max(System.monotonic_time(:millisecond) - started_ms, 0)

  defp parse_int(val, _fallback) when is_integer(val), do: val

  defp parse_int(val, fallback) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {parsed, ""} -> parsed
      _ -> fallback
    end
  end

  defp parse_int(_, fallback), do: fallback

  defp error_code(code) when is_atom(code), do: code
  defp error_code({code, _}) when is_atom(code), do: code
  defp error_code(_), do: :snmp_walk_error

  defp format_error(:forbidden), do: "You do not have permission to run SNMP walks (snmp.walk.run required)."
  defp format_error(:invalid_oid), do: "Root OID must contain dot-separated numeric arcs (e.g. 1.3.6.1.2.1.1)."
  defp format_error(:no_snmp_credentials), do: "No SNMP credentials configured for this device."
  defp format_error(:incomplete_snmpv3_credentials), do: "SNMPv3 credentials for this device are incomplete."
  defp format_error(:no_agent_for_device), do: "This device has no assigned agent to execute an SNMP walk."
  defp format_error(:missing_device_ip), do: "This device has no reachable IP address."
  defp format_error(:device_not_found), do: "Selected device was not found."
  defp format_error({:agent_busy, _}), do: "The assigned agent is busy with other SNMP walks. Try again shortly."
  defp format_error({:agent_offline, agent_id}), do: "Agent #{agent_id} is offline and cannot execute an SNMP walk."
  defp format_error(:raw_credentials_not_allowed), do: "Raw SNMP credentials are not allowed; use CNPG profiles."
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: "SNMP walk failed: #{inspect(reason)}"

  defp walk_module do
    Application.get_env(:serviceradar_web_ng, :snmp_walk_module, Walk)
  end
end

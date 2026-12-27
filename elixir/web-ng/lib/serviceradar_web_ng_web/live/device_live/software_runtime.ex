defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareRuntime do
  @moduledoc """
  State and events of the Software tab of a device.

  The tab has three assigns: `:software` (what was read), `:software_view` (the
  pages, filter and opened package of the user) and `:software_commands` (what the
  user asked agents, and their answers).
  """

  import Phoenix.Component, only: [assign: 3, update: 3, to_form: 2]
  import Phoenix.LiveView, only: [start_async: 3]

  alias ServiceRadarWebNG.Inventory.EndpointInventoryRunner
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareData

  require Logger

  @ask_permission "endpoint_inventory.query"
  @scan_permission "endpoint_inventory.force_fresh_scan"
  @denied "You do not have permission to do this."
  @lists Map.new(SoftwareData.lists(), &{Atom.to_string(&1), &1})
  @openable_lists Map.new(SoftwareData.openable_lists(), &{Atom.to_string(&1), &1})

  # Core stores a finished scan a moment after the agent reports it.
  @refresh_after_scan_ms [5_000, 30_000]

  @source "web-ng-device-detail"
  @ask_ttl_seconds 30
  @scan_ttl_seconds 120

  def assign_defaults(socket, opts \\ []) do
    socket
    |> assign(:software, SoftwareData.empty())
    |> assign(:software_view, SoftwareData.default_view())
    |> assign(:software_commands, default_commands())
    |> assign(:software_loading, Keyword.get(opts, :loading, false))
    |> assign(:software_request_ref, nil)
  end

  defp default_commands do
    %{
      scan: :idle,
      scan_command: nil,
      scan_error: nil,
      host: question(:software_ask_host, %{"name" => "", "version" => "", "source" => ""}),
      hosts:
        question(:software_ask_hosts, %{
          "name" => "",
          "version" => "",
          "source" => "",
          "hosts" => "connected",
          "agent_ids" => ""
        })
    }
  end

  defp question(name, params), do: %{form: to_form(params, as: name), command: nil, answer: nil, error: nil}

  @doc "Whether the user may ask agents, and may start a scan."
  def permissions(scope), do: %{ask: RBAC.can?(scope, @ask_permission), scan: RBAC.can?(scope, @scan_permission)}

  @doc """
  Reads the software again without changing what the user looks at. Tests read it
  at once, so that the first render is complete.
  """
  def refresh(socket, device_uid, scope) do
    view = socket.assigns.software_view

    if Application.get_env(:serviceradar_web_ng, :env) == :test do
      show(socket, SoftwareData.load(scope, device_uid, view), view)
    else
      ref = make_ref()

      socket
      |> assign(:software_request_ref, ref)
      |> assign(:software_loading, not socket.assigns.software.has_inventory)
      |> start_async({:device_software, device_uid, ref}, fn -> {SoftwareData.load(scope, device_uid, view), view} end)
    end
  end

  def handle_loaded(socket, device_uid, ref, result) do
    if device_uid == socket.assigns.device_uid and ref == socket.assigns.software_request_ref do
      case result do
        {:ok, {software, view}} ->
          show(socket, software, view)

        {:exit, reason} ->
          Logger.warning("Reading the software of #{device_uid} failed: #{inspect(reason)}")
          show(socket, SoftwareData.failed(), socket.assigns.software_view)
      end
    else
      socket
    end
  end

  # The user may have changed the view while the software was read.
  defp show(socket, software, loaded_view) do
    view = socket.assigns.software_view

    software =
      if view == loaded_view or software.error,
        do: software,
        else: Enum.reduce(SoftwareData.lists(), software, &reload(&2, socket, &1, view))

    socket
    |> assign(:software, software)
    |> assign(:software_view, shown_view(view, software))
    |> assign(:software_loading, false)
    |> assign(:software_request_ref, nil)
  end

  # The pages that were read, which may be fewer than the user asked for.
  defp shown_view(view, %{error: error}) when is_binary(error), do: view

  defp shown_view(view, software) do
    pages = Map.new(view.pages, fn {list, _page} -> {list, software.lists[list].page} end)

    open =
      case {view.open, software.details} do
        {%{} = open, %{page: page}} -> %{open | page: page}
        {open, _details} -> open
      end

    %{view | pages: pages, open: open}
  end

  def handle_event("software_page", %{"list" => list, "page" => page}, socket) when is_map_key(@lists, list) do
    list = @lists[list]

    change_view(socket, list, fn view ->
      view |> put_in([:pages, list], page_number(page)) |> close(list)
    end)
  end

  def handle_event("software_filter", %{"software_filter" => params}, socket) do
    change_view(socket, :packages, fn view ->
      filter = %{
        name: text(params["name"]),
        source: text(params["source"]),
        vulnerable: params["vulnerable"] == "true"
      }

      %{view | filter: filter} |> put_in([:pages, :packages], 1) |> close(:packages)
    end)
  end

  def handle_event("software_toggle", %{"list" => list, "key" => key}, socket) when is_map_key(@openable_lists, list) do
    list = @openable_lists[list]

    change_details(socket, fn
      %{list: ^list, key: ^key} -> nil
      _other -> %{list: list, key: key, page: 1}
    end)
  end

  def handle_event("software_details_page", %{"page" => page}, socket) do
    change_details(socket, fn open -> open && %{open | page: page_number(page)} end)
  end

  def handle_event("software_scan", _params, socket), do: scan(socket)
  def handle_event("software_ask_host", %{"software_ask_host" => params}, socket), do: ask_host(socket, params)
  def handle_event("software_ask_hosts", %{"software_ask_hosts" => params}, socket), do: ask_hosts(socket, params)
  def handle_event(_event, _params, socket), do: socket

  defp close(%{open: %{list: list}} = view, list), do: %{view | open: nil}
  defp close(view, _list), do: view

  defp change_view(socket, list, change) do
    view = change.(socket.assigns.software_view)
    software = reload(socket.assigns.software, socket, list, view)

    socket
    |> assign(:software, software)
    |> assign(:software_view, shown_view(view, software))
  end

  defp change_details(socket, change) do
    view = Map.update!(socket.assigns.software_view, :open, change)
    %{current_scope: scope, device_uid: device_uid} = socket.assigns
    software = SoftwareData.put_details(socket.assigns.software, scope, device_uid, view)

    socket
    |> assign(:software, software)
    |> assign(:software_view, shown_view(view, software))
  end

  defp reload(software, socket, list, view) do
    SoftwareData.reload_list(software, socket.assigns.current_scope, socket.assigns.device_uid, list, view)
  end

  defp scan(socket) do
    %{current_scope: scope, device_uid: device_uid} = socket.assigns

    case EndpointInventoryRunner.force_fresh_scan(scope, device_uid, %{}, source: @source) do
      {:ok, %{command_id: command_id}} ->
        expect_answer(command_id, @scan_ttl_seconds)
        update(socket, :software_commands, &%{&1 | scan: :running, scan_command: command_id, scan_error: nil})

      {:error, reason} ->
        update(socket, :software_commands, &%{&1 | scan: :failed, scan_error: reason_text(reason)})
    end
  end

  defp ask_host(socket, params) do
    socket = put_question(socket, :host, form: to_form(params, as: :software_ask_host), answer: nil, error: nil)
    %{current_scope: scope, device_uid: device_uid} = socket.assigns

    request = Map.put(package_params(params), "limit", SoftwareData.page_size())

    case EndpointInventoryRunner.query_device(scope, device_uid, request, source: @source) do
      {:ok, %{command_id: command_id}} ->
        expect_answer(command_id, @ask_ttl_seconds)
        put_question(socket, :host, command: command_id)

      {:error, reason} ->
        put_question(socket, :host, command: nil, error: reason_text(reason))
    end
  end

  defp ask_hosts(socket, params) do
    socket = put_question(socket, :hosts, form: to_form(params, as: :software_ask_hosts), answer: nil, error: nil)
    scope = socket.assigns.current_scope

    request =
      params
      |> package_params()
      |> Map.merge(hosts_params(params))
      |> Map.put("partition_id", partition_id(socket))

    with {:ok, _query} <- EndpointInventoryRunner.package_query(request, "count", @source),
         {:ok, _agent_ids} <- EndpointInventoryRunner.asked_agents(request) do
      socket
      |> put_question(:hosts, command: :running)
      |> start_async(:software_ask_hosts, fn ->
        EndpointInventoryRunner.query_cohort(scope, request, source: @source)
      end)
    else
      {:error, reason} -> put_question(socket, :hosts, command: nil, error: reason_text(reason))
    end
  end

  defp package_params(params) do
    for {key, value} <- Map.take(params, ~w(name version source)),
        text = text(value),
        into: %{},
        do: {key, text}
  end

  defp hosts_params(%{"hosts" => "selected"} = params) do
    agent_ids =
      params
      |> Map.get("agent_ids", "")
      |> to_string()
      |> String.split([",", "\n", "\r", "\t", " "], trim: true)

    %{"hosts" => "selected", "agent_ids" => agent_ids}
  end

  defp hosts_params(_params), do: %{}

  @doc """
  Takes the answers of the other hosts. Each is the result of a command to one
  agent, with the answer of the agent as its payload.
  """
  def handle_hosts_answer(socket, {:ok, {:ok, answer}}) do
    hosts =
      for result <- value(answer, :results) || [], value(result, :success) == true do
        %{agent_id: value(result, :agent_id), matched: value(value(result, :payload), :matched) == true}
      end

    put_question(socket, :hosts, command: nil, answer: %{coverage: value(answer, :coverage) || %{}, hosts: hosts})
  end

  def handle_hosts_answer(socket, {:ok, {:error, reason}}),
    do: put_question(socket, :hosts, command: nil, error: reason_text(reason))

  def handle_hosts_answer(socket, {:exit, reason}) do
    Logger.warning("Asking other hosts about a package failed: #{inspect(reason)}")
    put_question(socket, :hosts, command: nil, error: "The hosts could not be asked.")
  end

  defp put_question(socket, key, changes) do
    update(socket, :software_commands, fn commands ->
      Map.update!(commands, key, &Map.merge(&1, Map.new(changes)))
    end)
  end

  @doc "Takes the answer of an agent to a command of this page."
  def handle_command_result(socket, msg) do
    command_id = to_string(value(msg, :command_id))
    commands = socket.assigns.software_commands
    error = if value(msg, :success) != true, do: value(msg, :failure_reason) || value(msg, :message) || "No answer"

    cond do
      command_id == commands.scan_command ->
        if is_nil(error), do: Enum.each(@refresh_after_scan_ms, &Process.send_after(self(), :refresh_software, &1))

        assign(socket, :software_commands, %{
          commands
          | scan: if(error, do: :failed, else: :finished),
            scan_command: nil,
            scan_error: error
        })

      command_id == commands.host.command ->
        put_question(socket, :host, command: nil, error: error, answer: if(is_nil(error), do: value(msg, :payload)))

      true ->
        socket
    end
  end

  # An agent that went away does not answer, and nothing else reports that.
  defp expect_answer(command_id, ttl_seconds) do
    no_answer = %{
      command_type: "endpoint_inventory.no_answer",
      command_id: command_id,
      success: false,
      message: "The agent did not answer."
    }

    Process.send_after(self(), {:command_result, no_answer}, to_timeout(second: ttl_seconds + 5))
  end

  defp partition_id(socket), do: value(socket.assigns[:device_row], :partition_id) || "default"

  defp page_number(page) do
    case Integer.parse(to_string(page)) do
      {number, _rest} when number > 0 -> number
      _invalid -> 1
    end
  end

  defp value(%{} = map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
  defp value(_missing, _key), do: nil

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp text(_missing), do: nil

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(:forbidden), do: @denied
  defp reason_text(:no_agent_for_device), do: "There is no agent on this host."
  defp reason_text(:missing_package_name), do: "Enter the name of a package."
  defp reason_text(:missing_agent_ids), do: "Enter the id of at least one agent."
  defp reason_text({:rate_limited, _bucket, seconds}), do: "A scan was started recently. Try again in #{seconds} seconds."
  defp reason_text(reason) when is_tuple(reason) and tuple_size(reason) > 0, do: reason |> elem(0) |> reason_text()
  defp reason_text(:agent_offline), do: "The agent is not connected."
  defp reason_text(:agent_capability_missing), do: "The agent on this host does not support this."

  defp reason_text(reason) when is_atom(reason),
    do: "This did not work: #{reason |> Atom.to_string() |> String.replace("_", " ")}."

  defp reason_text(reason), do: inspect(reason)
end

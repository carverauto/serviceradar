defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Loading do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.EdgeRouteSafety

  def load_tab(socket, tab) do
    if connected?(socket) do
      socket
      |> assign(:loading, false)
      |> do_load_tab(tab.id)
    else
      assign(socket, :loading, true)
    end
  end

  def do_load_tab(socket, "channels") do
    scope = socket.assigns.current_scope
    channels = Data.list_channels(scope)

    socket
    |> assign(:channel_index, trim_index(channels))
    |> assign(:providers, active_providers(scope))
    |> stream(:channels, channels, reset: true)
  end

  def do_load_tab(socket, "routes") do
    scope = socket.assigns.current_scope
    routes = Data.list_routes(scope)
    policies = Data.list_policies(scope)
    index = channel_index_for(scope)

    socket
    |> assign(:channel_index, index)
    |> assign(:policies, policies)
    |> assign(:schedules, Data.list_schedules(scope))
    |> assign(:policy_warnings, policy_warnings(policies, index))
    |> stream(:routes, routes, reset: true)
  end

  def do_load_tab(socket, "silences") do
    scope = socket.assigns.current_scope
    silences = Data.list_silences(scope)
    summary = Data.suppression_summary(scope, DateTime.shift(DateTime.utc_now(), week: -1))

    socket
    |> assign(:suppression, summary)
    |> assign(:silence_counts, summary.silences)
    |> stream(:silences, silences, reset: true)
  end

  def do_load_tab(socket, "providers") do
    scope = socket.assigns.current_scope

    socket
    |> assign(:channel_index, channel_index_for(scope))
    |> stream(:providers, Data.list_providers(scope), reset: true)
  end

  def do_load_tab(socket, "deliveries") do
    scope = socket.assigns.current_scope
    deliveries = Data.list_deliveries(scope, socket.assigns.filters, DateTime.utc_now())

    socket
    |> assign(:channel_index, channel_index_for(scope))
    |> stream(:deliveries, deliveries, reset: true)
  end

  def do_load_tab(socket, _tab), do: socket

  defp channel_index_for(scope) do
    if RBAC.can?(scope, Access.channels_view()) do
      scope |> Data.list_channels() |> trim_index()
    else
      %{}
    end
  end

  # A trimmed index rather than the full records: the escalation editor, the
  # failover picker, and the edge-route warning need identity and route, not the
  # provider configuration of every channel held in socket memory.
  defp trim_index(channels) do
    Map.new(channels, fn channel ->
      {to_string(channel.id),
       %{
         id: channel.id,
         name: channel.name,
         enabled: channel.enabled,
         execution_route: channel.execution_route,
         partition_id: channel.partition_id,
         agent_uid: channel.agent_uid,
         fail_closed: channel.fail_closed,
         fallback_channel_id: channel.fallback_channel_id,
         provider_status: EdgeRouteSafety.provider_status(channel)
       }}
    end)
  end

  defp active_providers(scope) do
    scope
    |> Data.list_providers()
    |> Enum.filter(&(&1.status == :active))
  end

  defp policy_warnings(policies, index) do
    policies
    |> Enum.flat_map(fn policy ->
      case EdgeRouteSafety.evaluate(policy_channel_sets(policy), index) do
        nil -> []
        warning -> [{to_string(policy.id), warning}]
      end
    end)
    |> Map.new()
  end

  defp policy_channel_sets(%{steps: steps}) when is_list(steps) do
    Enum.map(steps, fn step ->
      step
      |> Map.get(:step_channels, [])
      |> List.wrap()
      |> Enum.map(&to_string(&1.channel_id))
    end)
  end

  defp policy_channel_sets(_policy), do: []
end

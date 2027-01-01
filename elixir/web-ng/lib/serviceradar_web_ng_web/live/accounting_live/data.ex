defmodule ServiceRadarWebNGWeb.AccountingLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]

  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  def load_data(socket) do
    actor = actor_from(socket)

    {accounts, accounts_err} =
      case TrafficService.list_accounts(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load billing accounts: #{inspect(reason)}"}
      end

    {groups, groups_err} =
      case TrafficService.list_backbone_groups(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load backbone groups: #{inspect(reason)}"}
      end

    selected = socket.assigns[:selected_account] || List.first(accounts)
    selected_group = socket.assigns[:selected_group] || List.first(groups)

    socket =
      socket
      |> assign(:accounts, accounts)
      |> assign(:selected_account, selected)
      |> assign(:backbone_groups, groups)
      |> assign(:selected_group, selected_group)
      |> assign(:load_error, accounts_err || groups_err)
      |> assign(:telemetry_error, nil)

    socket =
      if selected do
        socket
        |> load_account_comparison(selected.id, actor)
        |> maybe_load_first_interface(selected)
      else
        socket |> assign(:comparison, nil) |> assign(:periods, [])
      end

    if selected_group do
      load_backbone_series(socket, actor)
    else
      assign(socket, :backbone_series, nil)
    end
  end

  def load_account_comparison(socket, account_id, actor) do
    case TrafficService.twelve_period_comparison(account_id, actor: actor) do
      {:ok, comparison} ->
        socket
        |> assign(:comparison, comparison)
        |> assign(:periods, Enum.reverse(comparison.periods))

      {:error, reason} ->
        socket
        |> assign(:comparison, nil)
        |> assign(:periods, [])
        |> assign(:load_error, "Unable to load billing periods: #{inspect(reason)}")
    end
  end

  def load_backbone_series(socket, actor) do
    group = socket.assigns.selected_group
    end_dt = DateTime.utc_now()
    start_dt = DateTime.shift(end_dt, day: -1)

    case TrafficService.backbone_group_series(group.id, start_dt, end_dt, actor: actor) do
      {:ok, series} ->
        socket
        |> assign(:backbone_series, series)
        |> assign(:telemetry_error, nil)

      {:error, reason} ->
        socket
        |> assign(:backbone_series, nil)
        |> assign(:telemetry_error, "Backbone telemetry unavailable: #{inspect(reason)}")
    end
  end

  def maybe_load_first_interface(socket, account) do
    first_iface =
      case account.port_members do
        [%{device_uid: dev, interface_uid: uid} | _]
        when is_binary(dev) and dev != "" and is_binary(uid) and uid != "" ->
          {dev, uid}

        _ ->
          nil
      end

    case first_iface do
      {dev, uid} ->
        load_dual_axis(socket, dev, uid)

      nil ->
        socket |> assign(:selected_interface, nil) |> assign(:dual_axis, nil)
    end
  end

  def load_dual_axis(socket, device_uid, interface_uid) do
    end_dt = DateTime.utc_now()
    start_dt = DateTime.shift(end_dt, day: -1)
    selected = %{device_uid: device_uid, interface_uid: interface_uid}

    case TrafficService.dual_axis_interface_series(interface_uid, start_dt, end_dt, device_uid: device_uid) do
      {:ok, dual} ->
        socket
        |> assign(:selected_interface, selected)
        |> assign(:dual_axis, dual)
        |> assign(:telemetry_error, nil)

      {:error, reason} ->
        socket
        |> assign(:selected_interface, selected)
        |> assign(:dual_axis, nil)
        |> assign(:telemetry_error, "Interface telemetry unavailable: #{inspect(reason)}")
    end
  end

  def selectable_interfaces(account, group) do
    account_ifaces =
      case account do
        %{port_members: list} when is_list(list) ->
          Enum.map(list, &%{device_uid: &1.device_uid, interface_uid: &1.interface_uid})

        _ ->
          []
      end

    group_ifaces =
      case group do
        %{members: %{"ports" => ports}} when is_list(ports) ->
          Enum.map(ports, fn p ->
            %{
              device_uid: Map.get(p, "device_uid", Map.get(p, :device_uid)),
              interface_uid: Map.get(p, "interface_uid", Map.get(p, :interface_uid))
            }
          end)

        _ ->
          []
      end

    (account_ifaces ++ group_ifaces)
    |> Enum.filter(fn %{device_uid: dev, interface_uid: iface} ->
      is_binary(dev) and dev != "" and is_binary(iface) and iface != ""
    end)
    |> Enum.uniq()
  end

  def parse_recipients(raw) do
    raw
    |> to_string()
    |> String.split([",", ";", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  def actor_from(socket) do
    case socket.assigns[:current_scope] do
      %{user: user} = scope when not is_nil(user) ->
        %{
          id: user.id,
          role: user.role,
          email: user.email,
          permissions: scope_permissions(scope)
        }

      _ ->
        nil
    end
  end

  defp scope_permissions(%{permissions: %MapSet{} = perms}), do: perms
  defp scope_permissions(%{user: user}), do: CoreRBAC.permissions_for_user(user)

  def has_permission?(%{permissions: %MapSet{} = perms}, key), do: CoreRBAC.Catalog.holds?(perms, key)

  def has_permission?(%{user: user}, key) when not is_nil(user), do: CoreRBAC.has_permission?(user, key)

  def has_permission?(_, _), do: false
end

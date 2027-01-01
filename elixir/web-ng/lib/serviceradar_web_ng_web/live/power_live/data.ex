defmodule ServiceRadarWebNGWeb.PowerLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]

  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  def load_data(socket) do
    actor = actor_from(socket)

    {edges, edges_err} =
      case PowerService.list_topology_edges(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load power topology: #{inspect(reason)}"}
      end

    {accounts, accounts_err} =
      case PowerService.list_billing_accounts(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load power billing accounts: #{inspect(reason)}"}
      end

    selected = socket.assigns[:selected_account] || List.first(accounts)

    socket =
      socket
      |> assign(:edges, edges)
      |> assign(:accounts, accounts)
      |> assign(:selected_account, selected)
      |> assign(:load_error, edges_err || accounts_err)

    if selected do
      load_account_comparison(socket, selected.id, actor)
    else
      socket |> assign(:comparison, nil) |> assign(:periods, [])
    end
  end

  def load_account_comparison(socket, account_id, actor) do
    case PowerService.twelve_period_comparison(account_id, actor: actor) do
      {:ok, comparison} ->
        socket
        |> assign(:comparison, comparison)
        |> assign(:periods, Enum.reverse(comparison.periods))

      {:error, reason} ->
        socket
        |> assign(:comparison, nil)
        |> assign(:periods, [])
        |> assign(:load_error, "Unable to load power billing periods: #{inspect(reason)}")
    end
  end

  def load_device_power(socket, uid) do
    socket =
      socket
      |> assign(:selected_device_uid, uid)
      |> assign(:inspect_device_form, to_form(%{"uid" => uid}, as: :device_power))

    case PowerService.device_power_overview(uid) do
      {:ok, overview} ->
        socket
        |> assign(:device_power, overview)
        |> assign(:telemetry_error, nil)

      {:error, reason} ->
        socket
        |> assign(:device_power, nil)
        |> assign(:telemetry_error, "Power telemetry unavailable for #{uid}: #{inspect(reason)}")
    end
  end

  def inspectable_device_uids(edges, accounts) do
    edge_uids = Enum.flat_map(edges, &[&1.source_uid, &1.target_uid])

    account_uids =
      Enum.flat_map(accounts, fn acct ->
        case acct.target_device_uids do
          list when is_list(list) -> list
          _ -> []
        end
      end)

    (edge_uids ++ account_uids)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  def normalize_uid(uid) when is_binary(uid) do
    case String.trim(uid) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def normalize_uid(_), do: nil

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

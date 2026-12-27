defmodule ServiceRadarWebNGWeb.Api.DeadLetterController do
  @moduledoc """
  HTTP/JSON API for inspecting, replaying, and purging edge-record dead letters.

  * `GET /api/admin/edge/dead-letters` (`settings.edge.manage`)
  * `POST /api/admin/edge/dead-letters/replay` (`settings.edge.manage`)
  * `POST /api/admin/edge/dead-letters/purge` (`settings.edge.manage`)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Edge.DeadLetters
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.RequireJsonObjectBody

  plug RequireJsonObjectBody when action in [:replay, :purge]

  @permission "settings.edge.manage"
  @selector_keys ~w(through_sequence all contract reason)

  @doc "GET /api/admin/edge/dead-letters"
  def index(conn, _params) do
    with {:ok, _scope} <- authorize_current(conn),
         {:ok, inventory} <- dead_letters_module().inventory() do
      json(conn, %{"data" => inventory})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/admin/edge/dead-letters/replay"
  def replay(conn, _params), do: execute_action(conn, :replay)

  @doc "POST /api/admin/edge/dead-letters/purge"
  def purge(conn, _params), do: execute_action(conn, :purge)

  defp execute_action(conn, action) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- authorize_current(conn),
         {:ok, group} <- parse_group(params),
         {:ok, summary} <- run_action(action, group, actor_map(scope)) do
      json(conn, %{"data" => serialize_summary(summary)})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  defp run_action(:replay, group, actor), do: dead_letters_module().replay(group, actor)
  defp run_action(:purge, group, actor), do: dead_letters_module().purge(group, actor)

  defp authorize_current(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        case RBAC.authorize_current(scope, [@permission]) do
          {:ok, fresh_scope} -> {:ok, fresh_scope}
          {:error, _reason} -> {:error, :forbidden}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  # Preserves presence of `:contract` and `:reason` keys when explicitly supplied
  # (including JSON `null` -> `nil`, which selects messages missing that header).
  # `all: true` selects every held dead letter and may not be combined with a
  # contract or reason filter. `through_sequence` (the inventory snapshot
  # boundary) is required so messages that arrived after the inspected inventory
  # are never selected.
  defp parse_group(params) do
    with :ok <- reject_unknown_keys(params),
         {:ok, through_sequence} <- parse_through_sequence(Map.get(params, "through_sequence")),
         {:ok, all?} <- parse_all(Map.get(params, "all", false)),
         {:ok, contract_opt} <- parse_header_filter(params, "contract"),
         {:ok, reason_opt} <- parse_header_filter(params, "reason") do
      filters =
        %{}
        |> maybe_put_header(:contract, contract_opt)
        |> maybe_put_header(:reason, reason_opt)

      cond do
        all? and map_size(filters) > 0 ->
          {:error, {:invalid_request, "all=true may not be combined with contract or reason"}}

        not all? and map_size(filters) == 0 ->
          {:error, {:invalid_request, "Specify contract, reason, or all=true to select dead letters"}}

        true ->
          {:ok, Map.put(filters, :through_sequence, through_sequence)}
      end
    end
  end

  defp reject_unknown_keys(params) do
    case params |> Map.keys() |> Enum.reject(&(&1 in @selector_keys)) do
      [] -> :ok
      unknown -> {:error, {:invalid_request, "Unknown selector fields: #{unknown |> Enum.sort() |> Enum.join(", ")}"}}
    end
  end

  defp parse_all(val) when is_boolean(val), do: {:ok, val}
  defp parse_all(_), do: {:error, {:invalid_request, "all must be a boolean"}}

  defp parse_header_filter(params, key) do
    case Map.fetch(params, key) do
      :error ->
        {:ok, :absent}

      {:ok, nil} ->
        {:ok, {:present, nil}}

      {:ok, val} when is_binary(val) ->
        case String.trim(val) do
          "" -> {:error, {:invalid_request, "#{key} must be a non-blank string or null"}}
          trimmed -> {:ok, {:present, trimmed}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "#{key} must be a non-blank string or null"}}
    end
  end

  defp maybe_put_header(group, _key, :absent), do: group
  defp maybe_put_header(group, key, {:present, value}), do: Map.put(group, key, value)

  defp parse_through_sequence(seq) when is_integer(seq) and seq > 0, do: {:ok, seq}

  defp parse_through_sequence(_), do: {:error, {:invalid_request, "through_sequence must be a positive integer"}}

  defp actor_map(%{user: user}) when is_map(user) do
    %{id: Map.get(user, :id), email: user |> Map.get(:email) |> to_string()}
  end

  defp serialize_summary(summary) do
    %{
      "action" => to_string(summary.action),
      "done" => summary.done,
      "kept" => summary.kept,
      "failed" => summary.failed,
      "errors" => summary.errors,
      "complete" => summary.complete,
      "error" => summary.error && inspect(summary.error)
    }
  end

  defp render_error(conn, :unauthorized) do
    send_error(conn, :unauthorized, "unauthorized", "Authentication required")
  end

  defp render_error(conn, :forbidden) do
    send_error(conn, :forbidden, "forbidden", "Missing settings.edge.manage permission")
  end

  defp render_error(conn, {:invalid_request, message}) do
    send_error(conn, :bad_request, "invalid_request", message)
  end

  defp render_error(conn, :no_coordinator) do
    send_error(conn, :service_unavailable, "no_coordinator", "No cluster coordinator is reachable")
  end

  defp render_error(conn, {:badrpc, reason}) do
    send_error(conn, :service_unavailable, "coordinator_rpc_failed", "Coordinator RPC failed: #{inspect(reason)}")
  end

  defp render_error(conn, reason) do
    send_error(conn, :bad_gateway, "dead_letters_error", inspect(reason))
  end

  defp dead_letters_module do
    Application.get_env(:serviceradar_web_ng, :edge_dead_letters_module, DeadLetters)
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end

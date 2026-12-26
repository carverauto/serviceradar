defmodule ServiceRadarWebNGWeb.Api.EndpointInventoryCommandController do
  @moduledoc """
  HTTP/JSON API for on-demand endpoint-inventory cache queries and scans.

  * `POST /api/v1/devices/:uid/endpoint-inventory/query` (`endpoint_inventory.query`)
  * `POST /api/v1/endpoint-inventory/cohort-query` (`endpoint_inventory.query`)
  * `POST /api/v1/devices/:uid/endpoint-inventory/scan` (`endpoint_inventory.force_fresh_scan`)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Inventory.EndpointInventoryRunner
  alias ServiceRadarWebNG.RBAC

  @ask_permission "endpoint_inventory.query"
  @scan_permission "endpoint_inventory.force_fresh_scan"

  @doc "POST /api/v1/devices/:uid/endpoint-inventory/query"
  def query(conn, %{"uid" => uid} = params) do
    with {:ok, scope} <- authorize_current(conn, @ask_permission),
         {:ok, result} <- EndpointInventoryRunner.query_device(scope, uid, params, source: "api") do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => result})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/endpoint-inventory/cohort-query"
  def cohort_query(conn, params) when is_map(params) do
    with {:ok, scope} <- authorize_current(conn, @ask_permission),
         {:ok, answer} <- EndpointInventoryRunner.query_cohort(scope, params, source: "api") do
      json(conn, %{"data" => answer})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/devices/:uid/endpoint-inventory/scan"
  def scan(conn, %{"uid" => uid} = params) do
    with {:ok, scope} <- authorize_current(conn, @scan_permission),
         {:ok, result} <- EndpointInventoryRunner.force_fresh_scan(scope, uid, params, source: "api") do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => result})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  defp authorize_current(conn, permission) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        case RBAC.authorize_current(scope, [permission]) do
          {:ok, fresh_scope} -> {:ok, fresh_scope}
          {:error, _reason} -> {:error, :forbidden}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp render_error(conn, :unauthorized) do
    send_error(conn, :unauthorized, "unauthorized", "Authentication required")
  end

  defp render_error(conn, :forbidden) do
    send_error(conn, :forbidden, "forbidden", "Missing required endpoint inventory permission")
  end

  defp render_error(conn, :not_found) do
    send_error(conn, :not_found, "not_found", "Device not found")
  end

  defp render_error(conn, {:rate_limited, _bucket, seconds}) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(seconds))
    |> send_error(
      :too_many_requests,
      "rate_limited",
      "A scan was started recently. Try again in #{seconds} seconds."
    )
  end

  defp render_error(conn, :no_agent_for_device) do
    send_error(conn, :unprocessable_entity, "no_agent_for_device", "There is no agent on this host.")
  end

  defp render_error(conn, reason)
       when reason in [
              :invalid_uid,
              :missing_package_name,
              :missing_agent_ids,
              :invalid_mode,
              :invalid_limit,
              :invalid_partition_id,
              :invalid_timeout_ms,
              :invalid_sources
            ] do
    send_error(conn, :bad_request, Atom.to_string(reason), validation_message(reason))
  end

  defp render_error(conn, reason) when reason in [:agent_offline] do
    send_error(conn, :service_unavailable, "agent_offline", "The agent is not connected.")
  end

  defp render_error(conn, {:agent_offline, _agent_id}) do
    send_error(conn, :service_unavailable, "agent_offline", "The agent is not connected.")
  end

  defp render_error(conn, :agent_capability_missing) do
    send_error(
      conn,
      :unprocessable_entity,
      "agent_capability_missing",
      "The agent on this host does not support endpoint inventory."
    )
  end

  defp render_error(conn, {:agent_capability_missing, _agent_id, _capability}) do
    send_error(
      conn,
      :unprocessable_entity,
      "agent_capability_missing",
      "The agent on this host does not support endpoint inventory."
    )
  end

  defp render_error(conn, {:agent_busy, _detail}) do
    send_error(conn, :conflict, "agent_busy", "The agent already has an active endpoint inventory command.")
  end

  defp render_error(conn, reason) do
    send_error(conn, :bad_gateway, "dispatch_failed", format_reason(reason))
  end

  defp validation_message(:invalid_uid), do: "Invalid device uid"
  defp validation_message(:missing_package_name), do: "name is required"
  defp validation_message(:missing_agent_ids), do: "agent_ids must contain at least one agent id"
  defp validation_message(:invalid_mode), do: "mode must be detail or count"
  defp validation_message(:invalid_limit), do: "limit must be a positive integer"
  defp validation_message(:invalid_partition_id), do: "partition_id must be a string"
  defp validation_message(:invalid_timeout_ms), do: "timeout_ms must be a positive integer"
  defp validation_message(:invalid_sources), do: "sources must be a non-empty list of strings"

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason) when is_tuple(reason) and tuple_size(reason) > 0, do: reason |> elem(0) |> format_reason()
  defp format_reason(reason), do: inspect(reason)

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end

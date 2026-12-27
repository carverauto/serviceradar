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
  alias ServiceRadarWebNGWeb.Api.RequireJsonObjectBody

  @result_routing_fields [:gateway_node, "gateway_node", :response_subject, "response_subject"]

  plug RequireJsonObjectBody

  @doc "POST /api/v1/devices/:uid/endpoint-inventory/query"
  def query(conn, %{"uid" => uid}) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, result} <- EndpointInventoryRunner.query_device(scope, uid, params, source: "api") do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => result})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/endpoint-inventory/cohort-query"
  def cohort_query(conn, _params) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, answer} <- EndpointInventoryRunner.query_cohort(scope, params, source: "api") do
      json(conn, %{"data" => sanitize_cohort_answer(answer)})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/devices/:uid/endpoint-inventory/scan"
  def scan(conn, %{"uid" => uid}) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         {:ok, result} <- EndpointInventoryRunner.force_fresh_scan(scope, uid, params, source: "api") do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => result})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  defp current_user_scope(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) -> {:ok, scope}
      _ -> {:error, :unauthorized}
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

  defp render_error(conn, {:unknown_fields, fields}) do
    send_error(conn, :bad_request, "unknown_fields", "Unknown request fields: #{Enum.join(fields, ", ")}")
  end

  defp render_error(conn, {:inventory_lookup_failed, _reason}) do
    send_error(conn, :service_unavailable, "inventory_lookup_failed", "Device inventory lookup failed")
  end

  defp render_error(conn, :no_agent_for_device) do
    send_error(conn, :unprocessable_entity, "no_agent_for_device", "There is no agent on this host.")
  end

  defp render_error(conn, reason)
       when reason in [
              :invalid_uid,
              :missing_package_name,
              :invalid_package_filter,
              :missing_agent_ids,
              :invalid_hosts,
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

  defp render_error(conn, {:cohort_too_large, %{targeted: targeted, cap: cap}}) do
    send_error(
      conn,
      :unprocessable_entity,
      "cohort_too_large",
      "Cohort targets #{targeted} agents, which exceeds the limit of #{cap}."
    )
  end

  defp render_error(conn, {:cohort_too_large, _detail}) do
    send_error(conn, :unprocessable_entity, "cohort_too_large", "Cohort exceeds maximum target limit.")
  end

  defp render_error(conn, reason) do
    send_error(conn, :bad_gateway, "dispatch_failed", format_reason(reason))
  end

  defp validation_message(:invalid_uid), do: "Invalid device uid"
  defp validation_message(:missing_package_name), do: "name is required"
  defp validation_message(:invalid_package_filter), do: "name, version and source must be non-blank strings"
  defp validation_message(:missing_agent_ids), do: "agent_ids must be a non-empty array of non-blank agent ids"

  defp validation_message(:invalid_hosts),
    do: "hosts must be all or selected; agent_ids requires hosts selected or omitted"

  defp validation_message(:invalid_mode), do: "mode must be detail or count"
  defp validation_message(:invalid_limit), do: "limit must be an integer from 1 to 100, accepted only in detail mode"
  defp validation_message(:invalid_partition_id), do: "partition_id must be a non-blank string"
  defp validation_message(:invalid_timeout_ms), do: "timeout_ms must be an integer between 1000 and 15000"
  defp validation_message(:invalid_sources), do: "sources must be a list of 1 to 16 non-blank strings"

  defp sanitize_cohort_answer(answer) when is_map(answer) do
    answer
    |> Map.new(fn {k, v} -> {to_safe_key(k), v} end)
    |> Map.delete("response_subject")
    |> Map.update("results", [], &drop_result_routing_fields/1)
    |> Map.update("dispatches", [], &sanitize_dispatches/1)
    |> json_safe()
  end

  defp sanitize_cohort_answer(answer), do: json_safe(answer)

  defp drop_result_routing_fields(results) when is_list(results) do
    Enum.map(results, fn
      result when is_map(result) -> Map.drop(result, @result_routing_fields)
      other -> other
    end)
  end

  defp drop_result_routing_fields(other), do: other

  defp sanitize_dispatches(dispatches) when is_list(dispatches) do
    Enum.map(dispatches, fn
      entry when is_map(entry) ->
        entry
        |> Map.new(fn {k, v} -> {to_safe_key(k), v} end)
        |> sanitize_dispatch_reason()

      other ->
        other
    end)
  end

  defp sanitize_dispatches(other), do: other

  defp sanitize_dispatch_reason(%{"reason" => nil} = entry), do: entry
  defp sanitize_dispatch_reason(%{"reason" => reason} = entry), do: Map.put(entry, "reason", format_reason(reason))
  defp sanitize_dispatch_reason(entry), do: entry

  defp json_safe(%DateTime{} = value), do: value
  defp json_safe(%NaiveDateTime{} = value), do: value
  defp json_safe(%Date{} = value), do: value
  defp json_safe(%Time{} = value), do: value
  defp json_safe(value) when is_struct(value), do: value |> Map.from_struct() |> json_safe()
  defp json_safe(value) when is_map(value), do: Map.new(value, fn {k, v} -> {to_safe_key(k), json_safe(v)} end)
  defp json_safe(value) when is_list(value), do: Enum.map(value, &json_safe/1)
  defp json_safe(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&json_safe/1)

  defp json_safe(value) when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value) or is_atom(value),
    do: value

  defp json_safe(value), do: inspect(value)

  defp to_safe_key(key) when is_binary(key), do: key
  defp to_safe_key(key) when is_atom(key), do: Atom.to_string(key)
  defp to_safe_key(key) when is_integer(key) or is_float(key), do: to_string(key)
  defp to_safe_key(key), do: inspect(key)

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp format_reason({tag, detail}) when is_atom(tag) and is_binary(detail), do: "#{tag}: #{detail}"

  defp format_reason(reason) when is_tuple(reason) and tuple_size(reason) > 0, do: inspect(reason)
  defp format_reason(reason), do: inspect(reason)

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end

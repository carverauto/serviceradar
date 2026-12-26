defmodule ServiceRadarWebNGWeb.Api.MtrController do
  @moduledoc """
  HTTP/JSON API for on-demand single and bulk MTR diagnostics.

  * `POST /api/v1/diagnostics/mtr` / `POST /api/mobile/v1/diagnostics/mtr` (`scans.execute`)
  * `POST /api/v1/diagnostics/mtr/bulk` / `POST /api/mobile/v1/diagnostics/mtr/bulk` (`scans.execute`)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Diagnostics.MtrRunner
  alias ServiceRadarWebNG.RBAC

  plug ServiceRadarWebNGWeb.Api.RequireJsonObjectBody

  @run_permission "scans.execute"

  @doc "POST /api/v1/diagnostics/mtr (and /api/mobile/v1/diagnostics/mtr)"
  def create(conn, _params) do
    with {:ok, scope} <- authorize_current(conn),
         {:ok, params} <- body_params(conn),
         {:ok, result} <- MtrRunner.run_single(scope, params, strict?: true, authorize?: false) do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => result})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/diagnostics/mtr/bulk (and /api/mobile/v1/diagnostics/mtr/bulk)"
  def bulk(conn, _params) do
    with {:ok, scope} <- authorize_current(conn),
         {:ok, params} <- body_params(conn),
         {:ok, result} <- MtrRunner.run_bulk(scope, params, strict?: true, authorize?: false) do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => result})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  defp authorize_current(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        case RBAC.authorize_current(scope, [@run_permission]) do
          {:ok, fresh_scope} -> {:ok, fresh_scope}
          {:error, _reason} -> {:error, :permission_revoked}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp body_params(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}}), do: {:ok, %{}}
  defp body_params(%Plug.Conn{body_params: %{"_json" => _}}), do: {:error, :invalid_request}
  defp body_params(%Plug.Conn{body_params: %{} = body}), do: {:ok, body}
  defp body_params(_conn), do: {:error, :invalid_request}

  defp render_error(conn, :invalid_request) do
    send_error(conn, :bad_request, "invalid_request", "Request body must be a JSON object")
  end

  defp render_error(conn, :unauthorized) do
    send_error(conn, :unauthorized, "unauthorized", "Authentication required")
  end

  defp render_error(conn, reason) when reason in [:permission_revoked, :forbidden] do
    send_error(conn, :forbidden, "forbidden", "You do not have permission to run MTR traces")
  end

  defp render_error(conn, reason)
       when reason in [
              :missing_agent,
              :missing_target,
              :missing_targets,
              :invalid_targets,
              :invalid_target_query,
              :invalid_protocol,
              :invalid_execution_profile,
              :invalid_concurrency,
              :invalid_selector_limit,
              :invalid_tcp_port,
              :invalid_max_hops
            ] do
    send_error(conn, :bad_request, Atom.to_string(reason), validation_message(reason))
  end

  defp render_error(conn, :empty_srql_targets) do
    send_error(conn, :unprocessable_entity, "empty_srql_targets", "SRQL query returned no eligible targets")
  end

  defp render_error(conn, {:srql_query_failed, reason}) do
    send_error(conn, :bad_request, "srql_query_failed", "SRQL target resolution failed: #{inspect(reason)}")
  end

  defp render_error(conn, {:agent_offline, _agent_id}) do
    send_error(conn, :service_unavailable, "agent_offline", "Agent is offline")
  end

  defp render_error(conn, {:agent_busy, :too_many_concurrent_mtr_traces}) do
    send_error(
      conn,
      :conflict,
      "agent_busy",
      "Agent is already running the maximum number of concurrent MTR traces"
    )
  end

  defp render_error(conn, {:agent_busy, :bulk_mtr_job_running}) do
    send_error(conn, :conflict, "agent_busy", "Agent already has a bulk MTR job in progress")
  end

  defp render_error(conn, {:agent_capability_missing, _agent_id, _cap}) do
    send_error(conn, :unprocessable_entity, "agent_capability_missing", "Agent does not advertise MTR capability")
  end

  defp render_error(conn, reason) do
    send_error(conn, :bad_gateway, "dispatch_failed", "Failed to dispatch MTR command: #{inspect(reason)}")
  end

  defp validation_message(:missing_agent), do: "agent_id is required"
  defp validation_message(:missing_target), do: "target is required"
  defp validation_message(:missing_targets), do: "Provide at least one target or a target_query"

  defp validation_message(:invalid_targets),
    do: "targets must be an array of non-blank strings and may not be combined with target_query"

  defp validation_message(:invalid_target_query), do: "target_query must be a string"
  defp validation_message(:invalid_protocol), do: "protocol must be icmp, udp, or tcp"
  defp validation_message(:invalid_execution_profile), do: "execution_profile must be fast, balanced, or deep"
  defp validation_message(:invalid_concurrency), do: "concurrency must be an integer between 1 and 256"
  defp validation_message(:invalid_selector_limit), do: "selector_limit must be an integer between 1 and 500"
  defp validation_message(:invalid_tcp_port), do: "tcp_port must be an integer between 1 and 65535"
  defp validation_message(:invalid_max_hops), do: "max_hops must be an integer between 1 and 64"

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end

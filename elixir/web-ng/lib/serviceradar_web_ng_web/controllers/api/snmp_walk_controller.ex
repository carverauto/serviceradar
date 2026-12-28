defmodule ServiceRadarWebNGWeb.Api.SnmpWalkController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for on-demand SNMP walks.

  Both endpoints require `snmp.walk.run`:
  - `POST /api/v1/snmp/walk` -> `202 Accepted`
  - `GET /api/v1/snmp/walk/:id` -> `200 OK`

  Credentials are resolved exclusively from CNPG through `ServiceRadar.SNMP.Walk`.
  Raw plaintext community strings and SNMPv3 passwords are rejected.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.SNMP.Walk
  alias ServiceRadarWebNGWeb.Api.UserScope

  @doc "POST /api/v1/snmp/walk"
  def create(conn, params) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, data} <- walk_module().start_walk(scope, params) do
      conn
      |> put_status(:accepted)
      |> json(%{"data" => data})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "GET /api/v1/snmp/walk/:id"
  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, data} <- walk_module().get_walk(scope, id) do
      json(conn, %{"data" => data})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  defp walk_module do
    Application.get_env(:serviceradar_web_ng, :snmp_walk_module, Walk)
  end

  defp render_error(conn, :unauthorized) do
    send_error(conn, :unauthorized, "unauthorized", "Authentication required")
  end

  defp render_error(conn, :forbidden) do
    send_error(conn, :forbidden, "forbidden", "Insufficient permissions (snmp.walk.run required)")
  end

  defp render_error(conn, :raw_credentials_not_allowed) do
    send_error(
      conn,
      :bad_request,
      "raw_credentials_not_allowed",
      "Raw SNMP credentials are not accepted; configure credentials in Settings -> SNMP / Credentials"
    )
  end

  defp render_error(conn, :missing_device_uid) do
    send_error(conn, :bad_request, "missing_device_uid", "device_uid is required")
  end

  defp render_error(conn, :invalid_oid) do
    send_error(
      conn,
      :bad_request,
      "invalid_oid",
      "OID must contain dot-separated unsigned integers"
    )
  end

  defp render_error(conn, :invalid_command_id) do
    send_error(conn, :bad_request, "invalid_command_id", "Walk command ID must be a valid UUID")
  end

  defp render_error(conn, :invalid_max_varbinds) do
    send_error(conn, :bad_request, "invalid_max_varbinds", "max_varbinds must be an integer (1-1000)")
  end

  defp render_error(conn, :invalid_timeout_seconds) do
    send_error(
      conn,
      :bad_request,
      "invalid_timeout_seconds",
      "timeout_seconds must be an integer (1-30)"
    )
  end

  defp render_error(conn, :device_not_found) do
    send_error(conn, :not_found, "device_not_found", "Managed device not found")
  end

  defp render_error(conn, :not_found) do
    send_error(conn, :not_found, "not_found", "SNMP walk command not found")
  end

  defp render_error(conn, :missing_device_ip) do
    send_error(conn, :unprocessable_entity, "missing_device_ip", "Device has no reachable IP address")
  end

  defp render_error(conn, :no_agent_for_device) do
    send_error(
      conn,
      :unprocessable_entity,
      "no_agent_for_device",
      "Device has no assigned agent to execute an SNMP walk"
    )
  end

  defp render_error(conn, :no_snmp_credentials) do
    send_error(
      conn,
      :unprocessable_entity,
      "no_snmp_credentials",
      "No SNMP credentials configured for this device"
    )
  end

  defp render_error(conn, :incomplete_snmpv3_credentials) do
    send_error(
      conn,
      :unprocessable_entity,
      "incomplete_snmpv3_credentials",
      "SNMPv3 credentials for this device are incomplete"
    )
  end

  defp render_error(conn, {:agent_busy, reason}) do
    send_error(conn, :too_many_requests, "agent_busy", "Agent is busy: #{reason}")
  end

  defp render_error(conn, {:agent_offline, agent_id}) do
    send_error(
      conn,
      :service_unavailable,
      "agent_offline",
      "Agent #{agent_id} is offline and cannot execute an SNMP walk"
    )
  end

  defp render_error(conn, reason) do
    send_error(conn, :unprocessable_entity, "snmp_walk_error", inspect(reason))
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end

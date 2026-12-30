defmodule ServiceRadarWebNGWeb.Api.GnmiAssignmentController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for reading compiled gNMI target
  assignments and sync statuses.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Gnmi
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  def index(conn, params) do
    scope = get_scope(conn)

    with {:ok, assignments} <- gnmi_module().list_assignments(scope, params) do
      devices = batch_devices_by_uid(scope, Enum.map(assignments, & &1.device_uid))
      json(conn, %{"data" => Enum.map(assignments, &assignment_to_json(&1, devices))})
    end
  end

  def show(conn, %{"id" => id}) do
    scope = get_scope(conn)

    with {:ok, assignment} <- gnmi_module().get_assignment(scope, id) do
      devices = batch_devices_by_uid(scope, [assignment.device_uid])
      json(conn, %{"data" => assignment_to_json(assignment, devices)})
    end
  end

  defp assignment_to_json(assignment, devices) do
    device = Map.get(devices, assignment.device_uid)

    %{
      id: assignment.id,
      profile_id: assignment.profile_id,
      override_id: Map.get(assignment, :override_id),
      device_uid: assignment.device_uid,
      device_hostname: device_hostname(device),
      pool_id: assignment.pool_id,
      partition_id: assignment.partition_id,
      endpoint: assignment.endpoint,
      server_name: assignment.server_name,
      tunnel_target_id: assignment.tunnel_target_id,
      connection_mode: to_string(assignment.connection_mode),
      block_id: assignment.block_id,
      revision: assignment.revision,
      enabled: assignment.enabled,
      credential_secret_id: assignment.credential_secret_id,
      credential_grant_id: assignment.credential_grant_id,
      grant_expires_at: format_datetime(assignment.grant_expires_at),
      sync_status: to_string(assignment.sync_status),
      last_update_at: format_datetime(assignment.last_update_at),
      last_puback_at: format_datetime(assignment.last_puback_at),
      gap_count: assignment.gap_count,
      redacted_error: assignment.redacted_error,
      capabilities_cache: assignment.capabilities_cache || %{},
      inserted_at: format_datetime(assignment.inserted_at),
      updated_at: format_datetime(assignment.updated_at)
    }
  end

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: UserSessionAuth.format_datetime(dt)

  defp format_datetime(%NaiveDateTime{} = dt) do
    dt |> DateTime.from_naive!("Etc/UTC") |> UserSessionAuth.format_datetime()
  end

  defp batch_devices_by_uid(scope, device_uids) do
    mod = gnmi_module()

    if function_exported?(mod, :devices_by_uid, 2) do
      mod.devices_by_uid(scope, device_uids)
    else
      %{}
    end
  end

  defp device_hostname(%{hostname: hostname}) when is_binary(hostname) do
    case String.trim(hostname) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp device_hostname(_), do: nil

  defp get_scope(conn), do: conn.assigns[:current_scope]

  defp gnmi_module do
    Application.get_env(:serviceradar_web_ng, :gnmi_service, Gnmi)
  end
end

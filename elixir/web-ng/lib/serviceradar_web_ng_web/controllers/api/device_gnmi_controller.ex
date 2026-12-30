defmodule ServiceRadarWebNGWeb.Api.DeviceGnmiController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for per-device and per-interface
  gNMI telemetry collection controls.

  Delegates authorization, raw credential rejection, `:all` -> `:selected`
  scoping transitions, incremental desired-state reconciliation, and OCSF
  `1008` audit emission to `ServiceRadarWebNG.Gnmi.DeviceCollection`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Gnmi.DeviceCollection
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @doc "GET /api/devices/:uid/gnmi/collection"
  def show(conn, %{"uid" => uid}) do
    case service().get_collection(get_scope(conn), uid) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(view)})

      error ->
        handle_error(conn, error)
    end
  end

  @doc "PUT /api/devices/:uid/gnmi/collection"
  def update(conn, %{"uid" => uid} = params) do
    attrs = Map.delete(params, "uid")

    case service().upsert_override(get_scope(conn), uid, attrs) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(view)})

      error ->
        handle_error(conn, error)
    end
  end

  @doc "DELETE /api/devices/:uid/gnmi/collection"
  def delete(conn, %{"uid" => uid}) do
    case service().delete_override(get_scope(conn), uid) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(view)})

      error ->
        handle_error(conn, error)
    end
  end

  @doc """
  PUT /api/devices/:uid/interfaces/:interface_uid/gnmi

  Preserves slash-containing interface UIDs (such as URL-encoded
  `gnmi%3AEthernet1%2F1` or `Ethernet1%2F1`) verbatim.
  """
  def update_interface(conn, %{"uid" => uid} = params) do
    interface_uid =
      params["interface_uid"] ||
        Map.get(conn.query_params || %{}, "interface_uid")

    body = Map.drop(params, ["uid", "interface_uid"])

    case service().update_interface(get_scope(conn), uid, interface_uid, body) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(view)})

      error ->
        handle_error(conn, error)
    end
  end

  @doc "POST /api/devices/:uid/interfaces/gnmi/bulk"
  def bulk_update_interfaces(conn, %{"uid" => uid} = params) do
    interface_uids = params["interface_uids"]
    body = Map.drop(params, ["uid", "interface_uids"])

    case service().bulk_update_interfaces(get_scope(conn), uid, interface_uids, body) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(view)})

      error ->
        handle_error(conn, error)
    end
  end

  defp handle_error(conn, {:error, :raw_credentials_not_allowed}) do
    conn
    |> put_status(:bad_request)
    |> json(%{
      "error" => "raw_credentials_not_allowed",
      "message" => "Raw gNMI credentials are not accepted; configure credentials in Settings -> Networks -> Credentials"
    })
  end

  defp handle_error(conn, {:error, {:invalid_request, message}}) do
    conn
    |> put_status(:bad_request)
    |> json(%{"error" => "invalid_request", "message" => message})
  end

  defp handle_error(_conn, error), do: error

  defp view_to_json(view) do
    %{
      device_uid: view.device_uid,
      hostname: view.hostname,
      status: to_string(view.status),
      pause_reason: format_atom(view.pause_reason),
      matched_profile: profile_to_json(view.matched_profile),
      override: override_to_json(view.override),
      effective_config: effective_to_json(view.effective_config),
      interface_scope_mode: to_string(view.interface_scope_mode),
      interfaces: Enum.map(view.interfaces || [], &interface_to_json/1),
      capabilities: view.capabilities || %{},
      capability_suggestions: view.capability_suggestions || [],
      assignments: Enum.map(view.assignments || [], &assignment_to_json/1),
      credential_source: to_string(view.credential_source),
      sync: sync_to_json(view.sync)
    }
  end

  defp profile_to_json(nil), do: nil

  defp profile_to_json(profile) do
    %{
      id: profile.id,
      name: profile.name,
      preset: format_atom(profile.preset),
      pool_id: profile.pool_id,
      partition_id: profile.partition_id,
      port: profile.port,
      connection_mode: format_atom(profile.connection_mode),
      tls_mode: format_atom(profile.tls_mode),
      sample_interval_seconds: profile.sample_interval_seconds,
      heartbeat_interval_seconds: profile.heartbeat_interval_seconds,
      revision: profile.revision
    }
  end

  defp override_to_json(nil), do: nil

  defp override_to_json(override) do
    %{
      id: override.id,
      device_uid: override.device_uid,
      mode: format_atom(override.mode),
      enabled: override.enabled,
      preset: format_atom(override.preset),
      pool_id: override.pool_id,
      partition_id: override.partition_id,
      port: override.port,
      connection_mode: format_atom(override.connection_mode),
      tls_mode: format_atom(override.tls_mode),
      require_alpn_h2: override.require_alpn_h2,
      ca_pem_ref: override.ca_pem_ref,
      server_name_override: override.server_name_override,
      sample_interval_seconds: override.sample_interval_seconds,
      heartbeat_interval_seconds: override.heartbeat_interval_seconds,
      max_in_flight: override.max_in_flight,
      extra_subscriptions: override.extra_subscriptions || [],
      extra_metric_mappings: override.extra_metric_mappings || [],
      interface_scope_mode: format_atom(override.interface_scope_mode),
      credential_secret_id: override.credential_secret_id,
      credential_rule_id: override.credential_rule_id,
      revision: override.revision,
      inserted_at: format_datetime(override.inserted_at),
      updated_at: format_datetime(override.updated_at)
    }
  end

  defp effective_to_json(nil), do: nil

  defp effective_to_json(eff) do
    %{
      id: eff.id,
      name: eff.name,
      profile_id: eff.profile_id,
      override_id: eff.override_id,
      pool_id: eff.pool_id,
      partition_id: eff.partition_id,
      port: eff.port,
      connection_mode: format_atom(eff.connection_mode),
      tls_mode: format_atom(eff.tls_mode),
      require_alpn_h2: eff.require_alpn_h2,
      ca_pem_ref: eff.ca_pem_ref,
      server_name_override: eff.server_name_override,
      sample_interval_seconds: eff.sample_interval_seconds,
      heartbeat_interval_seconds: eff.heartbeat_interval_seconds,
      max_in_flight: eff.max_in_flight,
      preset: format_atom(eff.preset),
      interface_scope_mode: format_atom(eff.interface_scope_mode),
      subscriptions: eff.subscriptions || [],
      metric_mappings: eff.metric_mappings || [],
      revision: eff.revision
    }
  end

  defp interface_to_json(iface) do
    %{
      interface_uid: iface.interface_uid,
      interface_name: iface.interface_name,
      enabled: iface.enabled,
      counters: iface.counters || [],
      source: format_atom(iface.source)
    }
  end

  defp assignment_to_json(assignment) do
    %{
      id: assignment.id,
      profile_id: assignment.profile_id,
      override_id: Map.get(assignment, :override_id),
      device_uid: assignment.device_uid,
      pool_id: assignment.pool_id,
      endpoint: assignment.endpoint,
      connection_mode: format_atom(assignment.connection_mode),
      block_id: assignment.block_id,
      revision: assignment.revision,
      enabled: assignment.enabled,
      sync_status: format_atom(assignment.sync_status),
      gap_count: assignment.gap_count,
      redacted_error: assignment.redacted_error,
      last_puback_at: format_datetime(assignment.last_puback_at),
      updated_at: format_datetime(assignment.updated_at)
    }
  end

  defp sync_to_json(nil), do: nil
  defp sync_to_json({:ok, :deferred}), do: %{"status" => "deferred"}

  defp sync_to_json({:ok, summary}) when is_map(summary) do
    Map.new(summary, fn
      {k, v} when is_atom(v) -> {to_string(k), Atom.to_string(v)}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp sync_to_json({:error, _reason}), do: %{"status" => "failed"}
  defp sync_to_json(_), do: nil

  defp format_atom(nil), do: nil
  defp format_atom(val) when is_atom(val), do: Atom.to_string(val)
  defp format_atom(val), do: to_string(val)

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: UserSessionAuth.format_datetime(dt)

  defp format_datetime(%NaiveDateTime{} = dt) do
    dt |> DateTime.from_naive!("Etc/UTC") |> UserSessionAuth.format_datetime()
  end

  defp get_scope(conn), do: conn.assigns[:current_scope]

  defp service do
    Application.get_env(:serviceradar_web_ng, :device_gnmi_service, DeviceCollection)
  end
end

defmodule ServiceRadarWebNGWeb.Plugs.ControlPlaneAddonUpdatePolicy do
  @moduledoc """
  Private control-plane endpoints for reading and applying native add-on update
  policies (`manual_pin` or `track_latest_approved`) across an add-on's
  assignments and profiles on port 4001.

  Authenticated upstream by `ControlPlaneRuntimeAuth` (`:account` bearer token).
  """
  @behaviour Plug

  import Plug.Conn

  alias ServiceRadarWebNG.Plugins.AddonUpdatePolicy
  alias ServiceRadarWebNGWeb.ControlPlaneJSON

  @body_limit 4_096
  @addon_id_regex ~r/\A[a-z0-9][a-z0-9._-]{0,127}\z/
  @allowed_keys ~w(update_policy explicit_version_pin)

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case {conn.method, Enum.map(conn.path_info, &URI.decode/1)} do
      {"GET", ["v1", "addons", addon_id, "update-policy"]} ->
        handle_get(conn, addon_id)

      {"PUT", ["v1", "addons", addon_id, "update-policy"]} ->
        handle_put(conn, addon_id)

      {_, ["v1", "addons" | _]} ->
        respond(conn, 404, %{status: "not_found"})

      _ ->
        conn
    end
  end

  defp handle_get(conn, addon_id) do
    if valid_addon_id?(addon_id) do
      case policy_module().get_policy(addon_id, []) do
        {:ok, summary} ->
          respond(conn, 200, %{data: summary})

        {:error, _reason} ->
          respond(conn, 503, %{status: "storage_unavailable"})
      end
    else
      respond(conn, 400, %{status: "invalid_addon_id"})
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      respond(conn, 503, %{status: "storage_unavailable"})
  end

  defp handle_put(conn, addon_id) do
    if valid_addon_id?(addon_id) do
      case ControlPlaneJSON.read(conn, @body_limit) do
        {:ok, document, conn} ->
          apply_policy(conn, addon_id, document)

        {:error, status, reason, conn} ->
          respond(conn, status, %{status: reason})
      end
    else
      respond(conn, 400, %{status: "invalid_addon_id"})
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      respond(conn, 503, %{status: "storage_unavailable"})
  end

  defp apply_policy(conn, addon_id, document) when is_map(document) do
    unknown_keys = Map.keys(document) -- @allowed_keys

    if unknown_keys == [] do
      case policy_module().apply_policy(addon_id, document, []) do
        {:ok, result} ->
          respond(conn, 200, %{data: result})

        {:error, reason} when reason in [:invalid_update_policy, :invalid_explicit_version_pin] ->
          respond(conn, 422, %{status: "validation_error", reason: Atom.to_string(reason)})

        {:error, _reason} ->
          respond(conn, 503, %{status: "storage_unavailable"})
      end
    else
      respond(conn, 400, %{status: "invalid_request"})
    end
  end

  defp valid_addon_id?(addon_id) when is_binary(addon_id), do: addon_id =~ @addon_id_regex
  defp valid_addon_id?(_), do: false

  defp policy_module do
    Application.get_env(
      :serviceradar_web_ng,
      :control_plane_addon_update_policy_module,
      AddonUpdatePolicy
    )
  end

  defp respond(conn, status, payload) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
    |> halt()
  end
end

defmodule ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for CNPG-backed runtime feature
  toggles (`ServiceRadar.Security.RuntimeFeatureSettings`).

  Endpoints:
    * `GET /api/v1/settings/runtime-features`
    * `GET /api/v1/settings/runtime-features/:group`
    * `PATCH /api/v1/settings/runtime-features/:group`

  Explicitly denied to narrow-scoped mobile and CLI bearer tokens via
  `ServiceRadarWebNGWeb.Auth.NarrowScopes` (default-deny).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Security.RuntimeFeatureSettings
  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @doc """
  GET /api/v1/settings/runtime-features

  Returns all runtime feature toggle groups for which the caller holds at least
  one owning RBAC permission, with per-key filtering inside mixed-permission
  groups (such as `remote_access`).
  """
  def index(conn, _params) do
    actor = actor_from_conn(conn)
    meta = RuntimeFeatureSettingsRuntime.meta()

    groups =
      Enum.reduce(RuntimeFeatureSettings.groups(), %{}, fn group, acc ->
        toggles = permitted_group_toggles(group, actor)

        if toggles == [] do
          acc
        else
          Map.put(acc, Atom.to_string(group), Enum.map(toggles, &format_toggle/1))
        end
      end)

    json(conn, %{
      revision: meta.revision,
      updated_at: UserSessionAuth.format_datetime(meta.updated_at),
      groups: groups
    })
  end

  @doc """
  GET /api/v1/settings/runtime-features/:group
  """
  def show(conn, %{"group" => group_param}) do
    actor = actor_from_conn(conn)

    with {:ok, group} <- parse_group(group_param),
         :ok <- authorize_group(actor, group) do
      meta = RuntimeFeatureSettingsRuntime.meta()
      toggles = group |> permitted_group_toggles(actor) |> Enum.map(&format_toggle/1)

      json(conn, %{
        group: Atom.to_string(group),
        revision: meta.revision,
        updated_at: UserSessionAuth.format_datetime(meta.updated_at),
        toggles: toggles
      })
    else
      {:error, :unknown_group} ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "not_found", message: "Unknown runtime feature group"})

      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "forbidden", message: "Forbidden"})
    end
  end

  @doc """
  PATCH /api/v1/settings/runtime-features/:group

  Accepts a JSON object mapping toggle keys in `:group` to `true`, `false`, or
  `null` (which clears the DB override back to the deployment's bootstrap
  default).
  """
  def update(conn, %{"group" => group_param} = params) do
    actor = actor_from_conn(conn)
    payload = Map.delete(params, "group")

    with {:ok, group} <- parse_group(group_param),
         {:ok, updated} <-
           RuntimeFeatureSettings.update_group(
             group,
             payload,
             actor,
             context: %{request_id: List.first(get_resp_header(conn, "x-request-id"))}
           ) do
      RuntimeFeatureSettingsRuntime.put_record(updated)
      toggles = group |> permitted_group_toggles(actor) |> Enum.map(&format_toggle/1)

      json(conn, %{
        group: Atom.to_string(group),
        revision: updated.revision,
        updated_at: UserSessionAuth.format_datetime(updated.updated_at),
        toggles: toggles
      })
    else
      {:error, :unknown_group} ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "not_found", message: "Unknown runtime feature group"})

      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "forbidden", message: "Forbidden"})

      {:error, %Ash.Error.Forbidden{}} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "forbidden", message: "Forbidden"})

      {:error, {:invalid_toggle_key, key}} ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          error: "invalid_toggle_key",
          message: "Unknown toggle key '#{key}' for group '#{group_param}'"
        })

      {:error, {:invalid_toggle_value, key}} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: "invalid_toggle_value",
          message: "Toggle '#{key}' must be a boolean or null"
        })

      {:error, :invalid_payload} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_payload", message: "Expected a JSON object of toggle overrides"})

      {:error, error} ->
        {:error, error}
    end
  end

  defp parse_group(group_param) do
    case RuntimeFeatureSettings.parse_group(group_param) do
      {:ok, group} -> {:ok, group}
      :error -> {:error, :unknown_group}
    end
  end

  defp authorize_group(actor, group) do
    if RuntimeFeatureSettings.actor_can_access_group?(actor, group) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp permitted_group_toggles(group, actor) do
    group
    |> RuntimeFeatureSettings.group_keys()
    |> Enum.filter(&RuntimeFeatureSettings.actor_can_manage_key?(actor, &1))
    |> Enum.map(&RuntimeFeatureSettingsRuntime.describe/1)
  end

  defp format_toggle(toggle) do
    %{
      key: toggle.key,
      group: toggle.group,
      label: toggle.label,
      description: toggle.description,
      effective_enabled: toggle.effective_enabled,
      db_override: toggle.db_override,
      bootstrap_default: toggle.bootstrap_default,
      source: toggle.source,
      availability: toggle.availability,
      requires_permission: toggle.requires_permission
    }
  end

  defp actor_from_conn(%{assigns: %{current_scope: %{user: %{} = user, permissions: %MapSet{} = perms}}}) do
    Map.put(user, :permissions, perms)
  end

  defp actor_from_conn(%{assigns: %{current_scope: %{user: %{} = user}}}), do: user
  defp actor_from_conn(_conn), do: nil
end

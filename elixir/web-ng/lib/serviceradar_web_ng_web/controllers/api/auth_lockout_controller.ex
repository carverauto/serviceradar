defmodule ServiceRadarWebNGWeb.Api.AuthLockoutController do
  @moduledoc """
  JSON API controller for listing and unlocking account lockouts.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  require Ash.Query

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @perm_view "settings.audit.view"
  @perm_manage "settings.audit.manage"
  @max_limit 500
  @lookup_actor SystemActor.system(:auth_lockouts_api)

  @doc """
  GET /api/admin/auth/lockouts
  """
  def index(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_view]),
         {:ok, status_filter} <- parse_status_filter(params["status"]),
         {:ok, limit} <- parse_limit(params["limit"]) do
      query =
        AuthLockout
        |> Ash.Query.for_read(:read, %{}, scope: refreshed_scope)
        |> apply_status_filter(status_filter)
        |> Ash.Query.sort(locked_at: :desc)
        |> Ash.Query.limit(limit)

      case Ash.read(query, scope: refreshed_scope) do
        {:ok, rows} ->
          json(conn, %{lockouts: Enum.map(rows, &lockout_to_json/1)})

        {:error, error} ->
          {:error, error}
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_view} permission")

      {:error, :invalid_status} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_status", message: "status must be one of: all, active, cleared, expired"})

      {:error, :invalid_limit} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_limit", message: "limit must be an integer between 1 and #{@max_limit}"})
    end
  end

  @doc """
  POST /api/admin/auth/lockouts/:id/unlock
  """
  def unlock(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_manage]),
         {:ok, lockout_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %AuthLockout{} = lockout} <-
           AuthLockout |> Ash.get(lockout_id, actor: @lookup_actor, not_found_error?: false) |> normalize_get(),
         {:ok, reason} <- parse_reason(params["reason"]) do
      case lockout_status(lockout) do
        :active ->
          admin_id = to_string(refreshed_scope.user.id)

          case Lockouts.unlock(lockout, admin_id, reason) do
            {:ok, updated} -> json(conn, lockout_to_json(updated))
            {:error, :not_active} -> conflict(conn, "not_active", "Lockout is no longer active")
            {:error, error} -> {:error, error}
          end

        :cleared ->
          conflict(conn, "already_cleared", "Lockout is already cleared")

        :expired ->
          conflict(conn, "already_expired", "Lockout has already expired")
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :invalid_reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation_error", details: [%{field: "reason", message: "must be at most 256 characters"}]})

      {:error, error} ->
        {:error, error}
    end
  end

  defp normalize_get({:ok, %AuthLockout{} = lockout}), do: {:ok, lockout}
  defp normalize_get({:ok, nil}), do: {:error, :not_found}
  defp normalize_get({:error, _} = error), do: error

  defp parse_status_filter(nil), do: {:ok, :all}
  defp parse_status_filter(""), do: {:ok, :all}
  defp parse_status_filter("all"), do: {:ok, :all}
  defp parse_status_filter("active"), do: {:ok, :active}
  defp parse_status_filter("cleared"), do: {:ok, :cleared}
  defp parse_status_filter("expired"), do: {:ok, :expired}
  defp parse_status_filter(_), do: {:error, :invalid_status}

  defp parse_limit(nil), do: {:ok, 100}
  defp parse_limit(""), do: {:ok, 100}

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..@max_limit -> {:ok, n}
      _ -> {:error, :invalid_limit}
    end
  end

  defp parse_limit(n) when is_integer(n) and n in 1..@max_limit, do: {:ok, n}
  defp parse_limit(_), do: {:error, :invalid_limit}

  defp parse_reason(nil), do: {:ok, "manual_unlock"}
  defp parse_reason(""), do: {:ok, "manual_unlock"}

  defp parse_reason(reason) when is_binary(reason) do
    trimmed = String.trim(reason)

    cond do
      trimmed == "" -> {:ok, "manual_unlock"}
      String.length(trimmed) > 256 -> {:error, :invalid_reason}
      true -> {:ok, trimmed}
    end
  end

  defp parse_reason(_), do: {:error, :invalid_reason}

  defp apply_status_filter(query, :all), do: query

  defp apply_status_filter(query, :cleared) do
    Ash.Query.filter(query, not is_nil(cleared_at))
  end

  defp apply_status_filter(query, :active) do
    now = DateTime.utc_now()
    Ash.Query.filter(query, is_nil(cleared_at) and (is_nil(expires_at) or expires_at > ^now))
  end

  defp apply_status_filter(query, :expired) do
    now = DateTime.utc_now()
    Ash.Query.filter(query, is_nil(cleared_at) and not is_nil(expires_at) and expires_at <= ^now)
  end

  defp lockout_status(%AuthLockout{cleared_at: %DateTime{}}), do: :cleared

  defp lockout_status(%AuthLockout{expires_at: nil}), do: :active

  defp lockout_status(%AuthLockout{expires_at: expires_at}) do
    if DateTime.after?(expires_at, DateTime.utc_now()), do: :active, else: :expired
  end

  defp lockout_to_json(%AuthLockout{} = lockout) do
    %{
      id: lockout.id,
      actor_id: lockout.actor_id,
      status: Atom.to_string(lockout_status(lockout)),
      reason: lockout.reason,
      locked_by: lockout.locked_by,
      locked_at: format_datetime(lockout.locked_at),
      expires_at: format_datetime(lockout.expires_at),
      cleared_at: format_datetime(lockout.cleared_at),
      cleared_by: lockout.cleared_by,
      clear_reason: lockout.clear_reason
    }
  end

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)

  defp conflict(conn, error, message) do
    conn
    |> put_status(:conflict)
    |> json(%{error: error, message: message})
  end

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end

defmodule ServiceRadarWebNGWeb.Api.CliAuthPolicyController do
  @moduledoc """
  JSON API controller for reading and updating the CLI device-code auth policy.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthorizationSettings
  alias ServiceRadarWebNG.RBAC

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @policy_permission "cli.policy.manage"
  @policy_fields [:cli_auth_enabled, :cli_session_ttl_days, :cli_allowed_scopes]
  @scopes_message "must be a non-empty list with one scope per element (no whitespace or commas)"

  @doc """
  GET /api/admin/cli-auth-policy
  """
  def show(conn, _params) do
    scope = conn.assigns.current_scope

    with {:ok, _refreshed_scope} <- RBAC.authorize_current(scope, [@policy_permission]),
         {:ok, policy} <- current_policy() do
      json(conn, policy)
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@policy_permission} permission")

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  PUT /api/admin/cli-auth-policy
  """
  def update(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, _refreshed_scope} <- RBAC.authorize_current(scope, [@policy_permission]),
         {:ok, current} <- current_policy(),
         {:ok, attrs} <- build_attrs(params, current) do
      actor = SystemActor.system(:cli_auth_policy)

      case AuthorizationSettings.save_cli_policy(attrs, actor: actor) do
        {:ok, updated} -> json(conn, policy_to_json(updated))
        {:error, error} -> {:error, error}
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@policy_permission} permission")

      {:error, field, message} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation_error", details: [%{field: field, message: message}]})

      {:error, error} ->
        {:error, error}
    end
  end

  defp current_policy do
    actor = SystemActor.system(:cli_auth_policy)

    case AuthorizationSettings.get_settings(actor: actor, not_found_error?: false) do
      {:ok, %AuthorizationSettings{} = settings} ->
        {:ok, policy_to_json(settings)}

      {:ok, nil} ->
        {:ok, Map.new(@policy_fields, &{&1, Ash.Resource.Info.attribute(AuthorizationSettings, &1).default})}

      {:error, error} ->
        {:error, error}
    end
  end

  defp build_attrs(params, current) do
    with {:ok, enabled} <- parse_enabled(params, current.cli_auth_enabled),
         {:ok, ttl_days} <- parse_ttl_days(params, current.cli_session_ttl_days),
         {:ok, scopes} <- parse_scopes(params, current.cli_allowed_scopes) do
      {:ok,
       %{
         cli_auth_enabled: enabled,
         cli_session_ttl_days: ttl_days,
         cli_allowed_scopes: scopes
       }}
    end
  end

  defp parse_enabled(params, default) do
    if Map.has_key?(params, "cli_auth_enabled") do
      case params["cli_auth_enabled"] do
        v when is_boolean(v) -> {:ok, v}
        _ -> {:error, "cli_auth_enabled", "must be a boolean"}
      end
    else
      {:ok, default}
    end
  end

  defp parse_ttl_days(params, default) do
    if Map.has_key?(params, "cli_session_ttl_days") do
      case params["cli_session_ttl_days"] do
        n when is_integer(n) and n in 1..365 -> {:ok, n}
        _ -> {:error, "cli_session_ttl_days", "must be an integer between 1 and 365"}
      end
    else
      {:ok, default}
    end
  end

  defp parse_scopes(params, default) do
    if Map.has_key?(params, "cli_allowed_scopes") do
      case params["cli_allowed_scopes"] do
        [_ | _] = list ->
          if Enum.all?(list, &single_scope?/1) do
            {:ok, Enum.uniq(list)}
          else
            {:error, "cli_allowed_scopes", @scopes_message}
          end

        _ ->
          {:error, "cli_allowed_scopes", @scopes_message}
      end
    else
      {:ok, default}
    end
  end

  defp single_scope?(scope), do: is_binary(scope) and String.match?(scope, ~r/\A[^\s,]+\z/)

  defp policy_to_json(settings), do: Map.take(settings, @policy_fields)

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end

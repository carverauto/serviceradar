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
  @default_scopes ["dashboard.publish", "plugin.publish", "plugins.manage", "edge.manage"]

  @doc """
  GET /api/admin/cli-auth-policy
  """
  def show(conn, _params) do
    scope = conn.assigns.current_scope

    case RBAC.authorize_current(scope, [@policy_permission]) do
      {:ok, _refreshed_scope} ->
        actor = SystemActor.system(:cli_auth_policy)

        case AuthorizationSettings.get_settings(actor: actor) do
          {:ok, %AuthorizationSettings{} = settings} ->
            json(conn, policy_to_json(settings))

          _ ->
            json(conn, %{
              cli_auth_enabled: true,
              cli_session_ttl_days: 30,
              cli_allowed_scopes: @default_scopes
            })
        end

      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@policy_permission} permission")
    end
  end

  @doc """
  PUT /api/admin/cli-auth-policy
  """
  def update(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, _refreshed_scope} <- RBAC.authorize_current(scope, [@policy_permission]),
         current = current_policy(),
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
    end
  end

  defp current_policy do
    actor = SystemActor.system(:cli_auth_policy)

    case AuthorizationSettings.get_settings(actor: actor) do
      {:ok, %AuthorizationSettings{} = settings} ->
        %{
          cli_auth_enabled: settings.cli_auth_enabled == true,
          cli_session_ttl_days: settings.cli_session_ttl_days || 30,
          cli_allowed_scopes: settings.cli_allowed_scopes || @default_scopes
        }

      _ ->
        %{
          cli_auth_enabled: true,
          cli_session_ttl_days: 30,
          cli_allowed_scopes: @default_scopes
        }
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
        "true" -> {:ok, true}
        "false" -> {:ok, false}
        _ -> {:error, "cli_auth_enabled", "must be a boolean"}
      end
    else
      {:ok, default}
    end
  end

  defp parse_ttl_days(params, default) do
    if Map.has_key?(params, "cli_session_ttl_days") do
      case params["cli_session_ttl_days"] do
        n when is_integer(n) and n in 1..365 ->
          {:ok, n}

        s when is_binary(s) ->
          case Integer.parse(s) do
            {n, ""} when n in 1..365 -> {:ok, n}
            _ -> {:error, "cli_session_ttl_days", "must be an integer between 1 and 365"}
          end

        _ ->
          {:error, "cli_session_ttl_days", "must be an integer between 1 and 365"}
      end
    else
      {:ok, default}
    end
  end

  defp parse_scopes(params, default) do
    if Map.has_key?(params, "cli_allowed_scopes") do
      case params["cli_allowed_scopes"] do
        list when is_list(list) ->
          if Enum.all?(list, &is_binary/1) do
            scopes =
              list
              |> Enum.map(&String.trim/1)
              |> Enum.reject(&(&1 == ""))
              |> Enum.uniq()

            {:ok, scopes}
          else
            {:error, "cli_allowed_scopes", "must be a list of strings"}
          end

        value when is_binary(value) ->
          scopes =
            value
            |> String.split(~r/[\s,]+/, trim: true)
            |> Enum.uniq()

          {:ok, scopes}

        _ ->
          {:error, "cli_allowed_scopes", "must be a list of strings"}
      end
    else
      {:ok, default}
    end
  end

  defp policy_to_json(settings) do
    %{
      cli_auth_enabled: settings.cli_auth_enabled == true,
      cli_session_ttl_days: settings.cli_session_ttl_days || 30,
      cli_allowed_scopes: settings.cli_allowed_scopes || @default_scopes
    }
  end

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end

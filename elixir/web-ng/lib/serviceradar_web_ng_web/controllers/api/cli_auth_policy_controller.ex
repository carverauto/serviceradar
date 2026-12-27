defmodule ServiceRadarWebNGWeb.Api.CliAuthPolicyController do
  @moduledoc """
  JSON API controller for reading and updating the CLI device-code auth policy.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthorizationSettings
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Auth.NarrowScopes

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @policy_permission "cli.policy.manage"
  @policy_fields [:cli_auth_enabled, :cli_session_ttl_days, :cli_allowed_scopes]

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
         {:ok, attrs} <- build_attrs(params) do
      actor = SystemActor.system(:cli_auth_policy)

      case AuthorizationSettings.save_cli_policy(attrs, actor: actor, upsert_fields: Map.keys(attrs) ++ [:updated_at]) do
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

  defp build_attrs(params) do
    Enum.reduce_while(@policy_fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case Map.fetch(params, Atom.to_string(field)) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, value} ->
          case parse_field(field, value) do
            {:ok, parsed} -> {:cont, {:ok, Map.put(acc, field, parsed)}}
            {:error, _field, _message} = error -> {:halt, error}
          end
      end
    end)
  end

  defp parse_field(:cli_auth_enabled, value) when is_boolean(value), do: {:ok, value}
  defp parse_field(:cli_auth_enabled, _value), do: {:error, "cli_auth_enabled", "must be a boolean"}

  defp parse_field(:cli_session_ttl_days, value) when is_integer(value) and value in 1..365, do: {:ok, value}

  defp parse_field(:cli_session_ttl_days, _value),
    do: {:error, "cli_session_ttl_days", "must be an integer between 1 and 365"}

  defp parse_field(:cli_allowed_scopes, [_ | _] = scopes) do
    if Enum.all?(scopes, &(&1 in NarrowScopes.cli())) do
      {:ok, Enum.uniq(scopes)}
    else
      scopes_error()
    end
  end

  defp parse_field(:cli_allowed_scopes, _value), do: scopes_error()

  defp scopes_error do
    {:error, "cli_allowed_scopes",
     "must be a non-empty list of supported CLI scopes: #{Enum.join(Enum.sort(NarrowScopes.cli()), ", ")}"}
  end

  defp policy_to_json(settings), do: Map.take(settings, @policy_fields)

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end

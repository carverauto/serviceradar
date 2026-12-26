defmodule ServiceRadarWebNGWeb.Api.UserPreferencesController do
  @moduledoc """
  JSON API controller for self-service user preferences (timezone, default homepage),
  email updates, and password rotation.

  Enforces interactive user sessions (`typ: "api"` tokens and static API keys are
  rejected by `:interactive_user_only`), strict self-only scope, `Accounts.sudo_mode?/2`
  + IdP-managed guards on email/password changes, and `TokenRevocation.end_user_sessions`
  on password updates.
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Error.Invalid
  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Identity.Homepage, as: HomepageValue
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNG.Repo
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @password_manage_permission Constants.password_manage_permission()

  @doc """
  GET /api/v1/user/preferences
  """
  def show(conn, _params) do
    scope = conn.assigns.current_scope

    with {:ok, user} <- reload_self(scope) do
      json(conn, preferences_to_json(user, %{scope | user: user}))
    end
  end

  @doc """
  PATCH /api/v1/user/preferences
  """
  def update(conn, params) do
    scope = conn.assigns.current_scope
    has_timezone? = Map.has_key?(params, "timezone")
    has_homepage? = Map.has_key?(params, "homepage") or Map.has_key?(params, "homepage_choice")

    if not has_timezone? and not has_homepage? do
      conn
      |> put_status(:bad_request)
      |> json(%{error: "bad_request", message: "Provide timezone, homepage, or homepage_choice"})
    else
      with {:ok, user} <- reload_self(scope),
           user_scope = %{scope | user: user},
           {:ok, tz_changeset} <- validate_timezone_update(user, user_scope, params, has_timezone?),
           {:ok, hp_value} <- validate_homepage_update(user, user_scope, params, has_homepage?),
           {:ok, updated_user} <-
             apply_preference_updates(user, user_scope, tz_changeset, hp_value, has_homepage?) do
        json(conn, preferences_to_json(updated_user, %{user_scope | user: updated_user}))
      else
        {:error, message} when is_binary(message) ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation_error", details: [%{field: "homepage", message: message}]})

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  PUT /api/v1/user/email
  """
  def update_email(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, user} <- reload_self(scope) do
      cond do
        User.idp_managed_identity?(user) ->
          forbidden(
            conn,
            "idp_managed_identity",
            "Email for this account is managed by your identity provider."
          )

        not UserSessionAuth.sudo_authenticated?(conn) ->
          forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

        true ->
          user_scope = %{scope | user: user}

          attrs = %{
            email: params["email"],
            current_password: params["current_password"]
          }

          user
          |> Ash.Changeset.for_update(:update_email, attrs, scope: user_scope)
          |> Ash.update(scope: user_scope)
          |> case do
            {:ok, updated_user} ->
              json(conn, preferences_to_json(updated_user, %{user_scope | user: updated_user}))

            {:error, error} ->
              {:error, error}
          end
      end
    end
  end

  @doc """
  PUT /api/v1/user/password
  """
  def update_password(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, []),
         {:ok, user} <- reload_self(refreshed_scope) do
      user_scope = %{refreshed_scope | user: user}

      cond do
        User.idp_managed_identity?(user) ->
          forbidden(
            conn,
            "idp_managed_identity",
            "Password for this account is managed by your identity provider."
          )

        not RBAC.can?(user_scope, @password_manage_permission) ->
          forbidden(
            conn,
            "forbidden",
            "You are not allowed to change the password for this account."
          )

        not UserSessionAuth.sudo_authenticated?(conn) ->
          forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

        true ->
          password_params = Map.take(params, ~w(current_password password password_confirmation))

          case Accounts.change_user_password(user, password_params) do
            %Ecto.Changeset{valid?: false} = changeset ->
              {:error, changeset}

            _valid_changeset ->
              case Accounts.update_user_password(user, password_params, scope: user_scope) do
                {:ok, _updated} ->
                  TokenRevocation.end_user_sessions(user.id, :password_changed)
                  json(conn, %{status: "password_updated", sessions_revoked: true})

                {:error, error} ->
                  {:error, error}
              end
          end
      end
    else
      {:error, :permission_revoked} ->
        {:error, :unauthorized}

      {:error, error} ->
        {:error, error}
    end
  end

  defp reload_self(%{user: %{id: id}} = scope) when is_binary(id) do
    User.get_by_id(id, scope: scope)
  end

  defp validate_timezone_update(_user, _scope, _params, false), do: {:ok, nil}

  defp validate_timezone_update(user, scope, params, true) do
    changeset =
      Ash.Changeset.for_update(
        user,
        :update_timezone_preference,
        %{timezone: params["timezone"]},
        scope: scope
      )

    if changeset.valid? do
      {:ok, changeset}
    else
      {:error, Invalid.exception(errors: changeset.errors)}
    end
  end

  defp validate_homepage_update(_user, _scope, _params, false), do: {:ok, nil}

  defp validate_homepage_update(user, scope, params, true) do
    with {:ok, homepage} <- decode_homepage_param(params) do
      changeset =
        Ash.Changeset.for_update(
          user,
          :update_homepage_preference,
          %{homepage: homepage},
          scope: scope
        )

      if changeset.valid? do
        {:ok, homepage}
      else
        {:error, Invalid.exception(errors: changeset.errors)}
      end
    end
  end

  defp apply_preference_updates(user, scope, tz_changeset, homepage_value, has_homepage?) do
    case Repo.transaction(fn ->
           with {:ok, user} <- apply_timezone_changeset(user, scope, tz_changeset),
                {:ok, user} <- apply_homepage_update(user, %{scope | user: user}, homepage_value, has_homepage?) do
             user
           else
             {:error, error} -> Repo.rollback(error)
           end
         end) do
      {:ok, updated_user} -> {:ok, updated_user}
      {:error, error} -> {:error, error}
    end
  end

  defp apply_timezone_changeset(user, _scope, nil), do: {:ok, user}

  defp apply_timezone_changeset(_user, scope, changeset) do
    Ash.update(changeset, scope: scope)
  end

  defp apply_homepage_update(user, _scope, _homepage, false), do: {:ok, user}

  defp apply_homepage_update(_user, scope, homepage, true) do
    Homepage.set_user_homepage(scope, homepage)
  end

  defp decode_homepage_param(%{"homepage_choice" => choice}), do: Homepage.decode_choice(choice)
  defp decode_homepage_param(%{"homepage" => nil}), do: {:ok, nil}
  defp decode_homepage_param(%{"homepage" => map}) when is_map(map), do: HomepageValue.normalize(map)
  defp decode_homepage_param(%{"homepage" => _}), do: {:error, "must be a map or null"}

  defp preferences_to_json(user, scope) do
    stored = HomepageValue.stored(user.homepage)
    idp_managed? = User.idp_managed_identity?(user)

    %{
      id: user.id,
      email: to_string(user.email),
      display_name: user.display_name,
      timezone: user.timezone,
      homepage: stored,
      homepage_choice: Homepage.encode_choice(stored),
      resolved_homepage_path: Homepage.resolve(scope).path,
      idp_managed_identity: idp_managed?,
      has_password: has_password?(user),
      can_change_password: not idp_managed? and has_password?(user) and RBAC.can?(scope, @password_manage_permission)
    }
  end

  defp has_password?(%{hashed_password: hash}) when is_binary(hash) and hash != "", do: true
  defp has_password?(_), do: false

  defp forbidden(conn, error, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: error, message: message})
  end
end

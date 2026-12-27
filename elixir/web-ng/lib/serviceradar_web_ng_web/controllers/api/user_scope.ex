defmodule ServiceRadarWebNGWeb.Api.UserScope do
  @moduledoc """
  Resolves the user-bound scope of an operator API request.

  `fetch/1` requires a scope with a user. `authorize/2` also reloads that
  user's current authority and requires the given permissions.
  """

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC

  @spec fetch(Plug.Conn.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def fetch(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) -> {:ok, scope}
      _ -> {:error, :unauthorized}
    end
  end

  @spec authorize(Plug.Conn.t(), [String.t()]) :: {:ok, Scope.t()} | {:error, :unauthorized | :forbidden}
  def authorize(conn, permissions) do
    with {:ok, scope} <- fetch(conn) do
      case RBAC.authorize_current(scope, permissions) do
        {:ok, fresh_scope} -> {:ok, fresh_scope}
        {:error, _reason} -> {:error, :forbidden}
      end
    end
  end
end

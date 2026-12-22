defmodule ServiceRadarWebNG.OAuth.SessionLimits do
  @moduledoc """
  How long a grant may be refreshed.

  A refresh token lives for the client's idle limit, and an access token for its
  usual lifetime, both cut short by the grant's absolute limit. An SSO sign-in whose identity provider issued no refresh token
  cannot be re-checked later, so it gets the client's shorter limit, or no
  refresh token when the client defines none.
  """

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Client

  @doc "Whether each refresh can ask the identity provider if the session is live."
  @spec verifiable?(McpOAuthGrant.t()) :: boolean()
  def verifiable?(%McpOAuthGrant{idp_refresh_token: token}), do: is_binary(token) and token != ""

  @doc "Expiry of a refresh token issued at `now`, or why none may be issued."
  @spec refresh_expires_at(Client.t(), McpOAuthGrant.t(), DateTime.t()) ::
          {:ok, DateTime.t()} | :not_refreshable | :expired
  def refresh_expires_at(%Client{} = client, %McpOAuthGrant{} = grant, now) do
    idle = DateTime.shift(now, second: client.idle_seconds)

    case absolute_seconds(client, grant) do
      :not_refreshable -> :not_refreshable
      nil -> {:ok, idle}
      seconds -> earliest(idle, DateTime.shift(grant.inserted_at, second: seconds), now)
    end
  end

  @doc "Lifetime of an access token issued at `now`, cut short by the grant's absolute limit."
  @spec access_ttl_seconds(Client.t(), McpOAuthGrant.t(), DateTime.t()) :: pos_integer()
  def access_ttl_seconds(%Client{} = client, %McpOAuthGrant{} = grant, now) do
    case absolute_seconds(client, grant) do
      seconds when is_integer(seconds) ->
        grant.inserted_at
        |> DateTime.shift(second: seconds)
        |> DateTime.diff(now)
        |> min(OAuth.access_ttl_seconds())
        |> max(1)

      _none ->
        OAuth.access_ttl_seconds()
    end
  end

  defp absolute_seconds(client, %McpOAuthGrant{auth_method: :password}), do: client.absolute_seconds

  defp absolute_seconds(client, %McpOAuthGrant{auth_method: :oidc} = grant) do
    cond do
      verifiable?(grant) -> client.absolute_seconds
      is_integer(client.unverifiable_sso_seconds) -> client.unverifiable_sso_seconds
      true -> :not_refreshable
    end
  end

  defp absolute_seconds(_client, _grant), do: :not_refreshable

  defp earliest(idle, absolute, now) do
    if DateTime.after?(absolute, now) do
      {:ok, Enum.min([idle, absolute], DateTime)}
    else
      :expired
    end
  end
end

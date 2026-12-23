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
      _seconds -> earliest(idle, absolute_deadline(client, grant), now)
    end
  end

  @doc "When the grant's absolute limit ends it, or nil when it has none."
  @spec absolute_deadline(Client.t(), McpOAuthGrant.t()) :: DateTime.t() | nil
  def absolute_deadline(%Client{} = client, %McpOAuthGrant{} = grant) do
    case absolute_seconds(client, grant) do
      seconds when is_integer(seconds) -> DateTime.shift(grant.inserted_at, second: seconds)
      _none -> nil
    end
  end

  @doc """
  The signed expiry, in Unix seconds, and `expires_in` of an access token issued
  at `now`.

  The usual lifetime is cut at `deadline`. Both count whole seconds from `now`
  rounded up, so neither reaches past the deadline. Nothing is issued once no
  whole second is left.
  """
  @spec access_expiry(DateTime.t() | nil, DateTime.t()) :: {:ok, integer(), pos_integer()} | :expired
  def access_expiry(deadline, now) do
    issued = now |> DateTime.to_unix(:microsecond) |> Kernel.+(999_999) |> div(1_000_000)
    usual = issued + OAuth.access_ttl_seconds()
    expiry = if deadline, do: min(usual, DateTime.to_unix(deadline)), else: usual

    if expiry > issued, do: {:ok, expiry, expiry - issued}, else: :expired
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

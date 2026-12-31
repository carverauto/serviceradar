defmodule ServiceRadarWebNGWeb.BrowserApproval do
  @moduledoc """
  Stores what a user creates on a page that outlives the browser session: the
  approval of a CLI session and the credentials of an OAuth client.

  The rules on which browser session may do so are those for apps and MCP clients
  (see `ServiceRadarWebNG.OAuth.SessionApproval`).
  """

  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.OAuth.SessionApproval

  @doc """
  Runs `store` if the session `idp` describes may approve for `user`.

  A refusal returns the message for the person. Any other error is that of `store`:
  the reason of its `{:refused, reason}`, or its `{:error, _}` as an Ash error.
  """
  @spec run(User.t(), map(), Ash.Resource.t(), (User.t() -> {:ok, term()} | {:refused, atom()} | {:error, term()})) ::
          {:ok, term()} | {:error, String.t() | term()}
  def run(user, idp, resource, store) do
    # The transaction returns the plain record in its own `{:ok, _}`.
    unwrap = fn user -> with {:ok, record} <- store.(user), do: record end

    case SessionApproval.run(user, idp, [resource], unwrap) do
      {:error, reason} when reason in [:local_login_denied, :session_ended, :revocation_unavailable] ->
        {:error, refusal_message(reason, idp)}

      result ->
        result
    end
  end

  @doc "Returns the user-facing message for a session approval refusal."
  @spec refusal_message(:local_login_denied | :session_ended | :revocation_unavailable, map()) :: String.t()
  def refusal_message(:local_login_denied, %{auth_method: :passkey}) do
    "Passkey sign-in is no longer allowed for this account. Sign out, then sign in again."
  end

  def refusal_message(:local_login_denied, _idp) do
    "This account must sign in via your organization's SSO. Sign out, then sign in again with SSO."
  end

  def refusal_message(:session_ended, _idp) do
    "Your sign-in has ended. Sign in again."
  end

  def refusal_message(:revocation_unavailable, _idp) do
    "Your sign-in cannot be checked right now. Try again shortly."
  end

  @doc """
  Runs `store`, which creates the credentials of an OAuth client or a new secret
  for one, under the rules of `run/4`.
  """
  @spec client_credentials(User.t(), map(), (-> {:ok, client, String.t()} | {:error, term()})) ::
          {:ok, client, String.t()} | {:error, String.t() | term()}
        when client: OAuthClient.t()
  def client_credentials(user, idp, store) do
    store = fn _user -> with {:ok, client, secret} <- store.(), do: {:ok, {client, secret}} end

    with {:ok, {client, secret}} <- run(user, idp, OAuthClient, store),
         do: {:ok, client, secret}
  end
end

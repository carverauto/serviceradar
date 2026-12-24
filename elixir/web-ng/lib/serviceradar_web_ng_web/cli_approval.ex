defmodule ServiceRadarWebNGWeb.CliApproval do
  @moduledoc """
  Stores a user's approval of a CLI session, for both CLI approval pages.

  The rules on which browser session may approve are those for apps and MCP clients
  (see `ServiceRadarWebNG.OAuth.SessionApproval`).
  """

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.OAuth.SessionApproval

  @doc """
  Runs `store` if the session `idp` describes may approve for `user`.

  A refusal returns the message for the person. Any other error is that of `store`.
  """
  @spec run(User.t(), map(), Ash.Resource.t(), (User.t() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, String.t() | term()}
  def run(user, idp, resource, store) do
    # The transaction returns the plain record in its own `{:ok, _}`.
    unwrap = fn user -> with {:ok, record} <- store.(user), do: record end

    case SessionApproval.run(user, idp, [resource], unwrap) do
      {:error, :local_login_denied} ->
        {:error, "This account must sign in via your organization's SSO. Sign out, then sign in again with SSO."}

      {:error, :session_ended} ->
        {:error, "Your sign-in has ended. Sign in again."}

      result ->
        result
    end
  end
end

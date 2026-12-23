defmodule ServiceRadarWebNGWeb.OAuthRevocationController do
  @moduledoc """
  POST /oauth/revoke -- RFC 7009 revocation for the first-party public clients.

  Takes a refresh or access token with its `client_id` and ends the grant behind
  it. An unknown token gets the same empty 200 as a revoked one.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.OAuth.TokenResponse

  def create(conn, params) do
    grant = Server.revocable_grant(params)

    with :ok <- TokenResponse.rate_limit(conn, :oauth_grant, limit_key(grant)),
         {:ok, grant} <- grant,
         :ok <- revoke(grant) do
      send_resp(conn, 200, "")
    else
      failure -> TokenResponse.error(conn, failure)
    end
  end

  # Apart from the grant's refreshes, so a device that used those up can still sign out.
  defp limit_key({:ok, %{id: id}}), do: {:ok, {:revoke, id}}
  defp limit_key(unknown), do: unknown

  defp revoke(nil), do: :ok
  defp revoke(grant), do: Server.revoke_grant(grant, route: "/oauth/revoke")
end

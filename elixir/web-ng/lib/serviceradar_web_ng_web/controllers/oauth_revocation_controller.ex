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
    with :ok <- TokenResponse.rate_limit(conn),
         :ok <- Server.revoke_token(params) do
      send_resp(conn, 200, "")
    else
      failure -> TokenResponse.error(conn, failure)
    end
  end
end

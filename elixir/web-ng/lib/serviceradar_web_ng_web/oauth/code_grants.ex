defmodule ServiceRadarWebNGWeb.OAuth.CodeGrants do
  @moduledoc "The `authorization_code` and `refresh_token` grants of `POST /oauth/token`."

  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.OAuth.TokenResponse

  @spec authorization_code(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def authorization_code(conn, params),
    do: respond(conn, params, {:oauth_code, Server.known_code(params["code"])}, &Server.exchange_code/1)

  @spec refresh_token(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def refresh_token(conn, params),
    do: respond(conn, params, {:oauth_grant, Server.known_refresh(params["refresh_token"])}, &Server.refresh/1)

  defp respond(conn, params, {bucket, found}, grant) do
    with :ok <- TokenResponse.rate_limit(conn, bucket, found),
         {:ok, tokens} <- grant.(params) do
      TokenResponse.tokens(conn, tokens)
    else
      failure -> TokenResponse.error(conn, failure)
    end
  end
end

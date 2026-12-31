defmodule ServiceRadarWebNG.OAuth.AuthorizationCode do
  @moduledoc "Issues and validates a single-use authorization code under the grant lock."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.Pkce

  @actor SystemActor.system(:oauth_token)

  def issue(grant, request) do
    plaintext = OAuth.random_token()

    attrs = %{
      grant_id: grant.id,
      user_id: grant.user_id,
      client_id: grant.client_id,
      code_hash: OAuth.sha256_hex(plaintext),
      redirect_uri: request["redirect_uri"],
      code_challenge: request["code_challenge"],
      scope: grant.scope,
      expires_at: DateTime.shift(DateTime.utc_now(), second: OAuth.code_ttl_seconds())
    }

    with {:ok, _code} <- McpOAuthCode.create(attrs, actor: @actor), do: {:ok, plaintext}
  end

  def matches?(code, client, params) do
    is_nil(code.consumed_at) and DateTime.after?(code.expires_at, DateTime.utc_now()) and
      code.client_id == client.id and code.redirect_uri == params["redirect_uri"] and
      Client.redirect_allowed?(client, code.redirect_uri) and
      Pkce.valid_s256?(params["code_verifier"], code.code_challenge)
  end
end

defmodule ServiceRadarWebNGWeb.MobileOAuthHelpers do
  @moduledoc "Drives the mobile sign-in through the authorization server in database tests."

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @client_id "serviceradar-mobile"
  @redirect "com.serviceradar.mobile:/oauth/callback"

  def client_id, do: @client_id
  def redirect, do: @redirect

  @doc "A new installation: its ID, PKCE verifier and `/oauth/authorize` parameters."
  def installation(opts \\ []) do
    verifier = OAuth.random_token()
    id = Keyword.get(opts, :id, Ecto.UUID.generate())

    %{
      id: id,
      verifier: verifier,
      params: %{
        "response_type" => "code",
        "client_id" => @client_id,
        "redirect_uri" => @redirect,
        "code_challenge" => Pkce.challenge_s256(verifier),
        "code_challenge_method" => "S256",
        "scope" => "mobile",
        "state" => "state-1",
        "installation_id" => id,
        "device_name" => Keyword.get(opts, :device_name, "Test phone")
      }
    }
  end

  @doc "Signs `user` in on an installation, without the browser. Returns `{grant, tokens}`."
  def sign_in(user, installation, idp \\ %{auth_method: :password}) do
    {:ok, grant, url} = Server.complete_authorization(user, installation.params, idp)
    {:ok, tokens} = Server.exchange_code(code_params(code(url), installation))
    {grant, tokens}
  end

  def code(url), do: URI.decode_query(URI.parse(url).query)["code"]

  def code_params(code, installation) do
    %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => @redirect,
      "client_id" => @client_id,
      "code_verifier" => installation.verifier
    }
  end

  def refresh(token), do: Server.refresh(%{"refresh_token" => token, "client_id" => @client_id})

  def reload(grant), do: McpOAuthGrant.get_by_id!(grant.id, actor: actor())

  def usable_refresh_tokens(grant) do
    grant.id
    |> McpOAuthRefreshToken.list_by_grant!(actor: actor())
    |> Enum.count(&is_nil(&1.revoked_at))
  end

  @doc "An SSO identity for `sign_in/3`."
  def sso(attrs), do: Map.merge(%{auth_method: :oidc, idp_iss: "https://idp.example.com"}, Map.new(attrs))

  @doc "Saves the administrator's session limits."
  def set_limits(attrs) do
    case Ash.read_one!(AuthSettings, actor: actor()) do
      nil -> AuthSettings.create!(attrs, actor: actor())
      settings -> AuthSettings.update!(settings, attrs, actor: actor())
    end
  end

  @doc "Moves a sign-in and its refresh tokens `hours` into the past, in place of waiting."
  def age_sign_in(grant, hours) do
    ServiceRadar.Repo.update_all(
      from(g in {"mcp_oauth_grants", McpOAuthGrant},
        where: g.id == ^grant.id,
        update: [set: [inserted_at: datetime_add(g.inserted_at, ^(-hours), "hour")]]
      ),
      []
    )

    ServiceRadar.Repo.update_all(
      from(t in {"mcp_oauth_refresh_tokens", McpOAuthRefreshToken},
        where: t.grant_id == ^grant.id,
        update: [
          set: [
            inserted_at: datetime_add(t.inserted_at, ^(-hours), "hour"),
            expires_at: datetime_add(t.expires_at, ^(-hours), "hour")
          ]
        ]
      ),
      []
    )
  end

  defp actor, do: SystemActor.system(:oauth_token)
end

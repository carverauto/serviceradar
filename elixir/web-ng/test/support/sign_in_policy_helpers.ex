defmodule ServiceRadarWebNGWeb.SignInPolicyHelpers do
  @moduledoc "Sets, for one database test, what `LoginPolicy` decides from."

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.Users
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.MobileOAuthHelpers

  @app :serviceradar_web_ng
  @mcp_redirect "http://127.0.0.1:43721/callback"

  @doc "Puts the settings and the break-glass switch back after the test."
  def restore_sign_in_policy_on_exit do
    loader = Application.get_env(@app, :auth_settings_loader)
    auth = Application.get_env(@app, :auth, [])
    put_break_glass(false)

    on_exit(fn ->
      if loader,
        do: Application.put_env(@app, :auth_settings_loader, loader),
        else: Application.delete_env(@app, :auth_settings_loader)

      Application.put_env(@app, :auth, auth)
      forget_settings()
    end)
  end

  @doc "Serves settings with `mode`, or an error in their place."
  def put_auth_mode({:error, _reason} = error), do: put_loader(fn -> error end)

  def put_auth_mode(mode) do
    settings = %{is_enabled: mode != :password_only, mode: mode, provider_type: :oidc}
    put_loader(fn -> {:ok, settings} end)
  end

  @doc "Configure an invented HTTPS origin for browser passkey policy tests."
  def configure_passkey_origin do
    endpoint = ServiceRadarWebNGWeb.Endpoint
    config = Application.fetch_env!(@app, endpoint)
    on_exit(fn -> Application.put_env(@app, endpoint, config) end)
    url = [scheme: "https", host: "monitor.example.org", port: 8443]
    Application.put_env(@app, endpoint, Keyword.put(config, :url, url))
  end

  def put_passkey_policy(enabled) do
    attrs = %{mode: :password_only, is_enabled: false, passkeys_enabled: enabled}

    case Ash.read_one(AuthSettings, actor: actor()) do
      {:ok, nil} -> AuthSettings.create!(attrs, actor: actor())
      {:ok, settings} -> AuthSettings.update!(settings, attrs, actor: actor())
    end
  end

  def put_cached_passkey_policy(enabled) do
    settings = %{mode: :password_only, is_enabled: false, passkeys_enabled: enabled}
    put_loader(fn -> {:ok, settings} end)

    if :ets.whereis(ConfigCache) != :undefined do
      :ets.insert(ConfigCache, {:auth_settings, settings, System.monotonic_time(:millisecond) + 60_000})
    end
  end

  def put_break_glass(on?), do: Application.put_env(@app, :auth, force_local_login: on?, disable_sso: false)

  @doc "Turns the account's own permission for local sign-in on or off."
  def put_local_login(user, enabled) do
    user
    |> Ash.Changeset.for_update(:set_local_login, %{local_login_enabled: enabled}, actor: actor())
    |> Ash.update!()
  end

  @doc "Records what a password sign-in on a web form records on the account."
  def record_password_sign_in(%User{} = user) do
    {:ok, user} = Users.record_login(user, :password, actor: actor())
    user
  end

  def mcp_sign_in(user, idp) do
    verifier = OAuth.random_token()

    request = %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => @mcp_redirect,
      "code_challenge" => Pkce.challenge_s256(verifier),
      "scope" => "mcp read",
      "state" => "state-1"
    }

    {:ok, _grant, url} = Server.complete_authorization(user, request, idp)

    Server.exchange_code(%{
      "client_id" => "serviceradar-mcp",
      "code" => MobileOAuthHelpers.code(url),
      "redirect_uri" => @mcp_redirect,
      "code_verifier" => verifier
    })
  end

  defp put_loader(loader) do
    Application.put_env(@app, :auth_settings_loader, loader)
    forget_settings()
  end

  defp forget_settings do
    if :ets.whereis(ConfigCache) != :undefined, do: :ets.delete(ConfigCache, :auth_settings)
    :ok
  end

  defp actor, do: SystemActor.system(:sign_in_policy_test)
end

defmodule ServiceRadarWebNG.Auth.Guardian do
  @moduledoc """
  Guardian implementation for JWT token management.

  This module handles all JWT operations for ServiceRadar authentication:
  - Access tokens (short-lived, configurable; default 1 hour)
  - Refresh tokens (long-lived, configurable; default 30 days)
  - API tokens (client credentials, configurable expiration)

  ## Token Types

  Tokens include a "typ" claim to distinguish their purpose:
  - "access" - Browser session tokens
  - "refresh" - Token refresh grants
  - "api" - API tokens issued for a user
  - "rum_session_summary" - Web property tokens with an `oauth_client:<id>`
    subject, verified by `verify_rum_session_summary_token/1`
  - "docs_search" - Single-route docs-search tokens with an `oauth_client:<id>`
    subject, verified by `verify_docs_search_token/1`
  - "camera_media" - Tickets for one window of a camera's recordings, issued and
    verified by `ServiceRadarWebNGWeb.CameraMediaTicket`

  ## Token Revocation

  Tokens can be revoked via `ServiceRadarWebNG.Auth.TokenRevocation`.
  Revoked tokens are rejected during verification even if not expired.

  An API token also ends with what it was issued under: its authorization grant,
  or the OAuth client whose credentials bought it.

  ## Password sign-ins

  A token from a sign-in with a password carries `password_claims/0`. It is good
  only while its account may sign in with a password, whoever presents it.

  ## Integration with Permit

  The `build_claims/3` callback provides an extension point for adding
  Permit authorization context to tokens in the future.
  """

  use Guardian, otp_app: :serviceradar_web_ng

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Hooks
  alias ServiceRadarWebNG.Auth.Passkeys
  alias ServiceRadarWebNG.Auth.TokenRevocation

  @default_idle_timeout_seconds 60 * 60
  @default_absolute_timeout_seconds 30 * 24 * 60 * 60
  @default_api_token_ttl {1, :hour}
  @rum_session_summary_token_type "rum_session_summary"
  @docs_search_token_type "docs_search"
  @docs_search_scope OAuthClient.docs_search_scope()
  @password_claims %{"service_radar_auth_method" => "password"}

  @doc """
  Returns the subject identifier for a user.

  The subject is formatted as "user:<uuid>" to support future
  extension to other resource types.
  """
  @impl Guardian
  def subject_for_token(%User{id: id}, _claims) do
    {:ok, "user:#{id}"}
  end

  def subject_for_token(%OAuthClient{id: id, web_property_id: web_property_id}, _claims)
      when is_binary(web_property_id) do
    {:ok, "oauth_client:#{id}"}
  end

  def subject_for_token(%OAuthClient{id: id, web_property_id: nil, scopes: [@docs_search_scope]}, _claims) do
    {:ok, "oauth_client:#{id}"}
  end

  def subject_for_token(_, _) do
    {:error, :invalid_resource}
  end

  @doc """
  Loads a user from the subject claim.

  Extracts the user ID from the "user:<uuid>" format and loads
  the user from the database. A user who is no longer active is refused, so a
  token minted before deactivation stops authenticating on its next use, on
  every path that resolves the user from claims (session, bearer, LiveView).
  """
  @impl Guardian
  def resource_from_claims(%{"sub" => "user:" <> id}) do
    actor = SystemActor.system(:guardian)

    case Ash.get(User, id, actor: actor) do
      {:ok, %User{status: :active} = user} -> {:ok, user}
      {:ok, _user} -> {:error, :user_inactive}
      {:error, _} -> {:error, :user_not_found}
    end
  end

  def resource_from_claims(_claims) do
    {:error, :invalid_claims}
  end

  @doc """
  Builds claims for a token.

  Adds custom claims based on token type:
  - typ: Token type (access, refresh, api)
  - scopes: Permission scopes for API tokens
  - role: User's role for quick authorization checks

  This is the extension point for future Permit integration.
  """
  @impl Guardian
  def build_claims(claims, %User{} = user, opts) do
    token_type = Keyword.get(opts, :token_type, "access")
    scopes = Keyword.get(opts, :scopes, [])

    claims =
      claims
      |> Map.put("typ", token_type)
      |> Map.put("role", to_string(user.role))

    claims =
      if scopes == [] do
        claims
      else
        Map.put(claims, "scopes", Enum.map(scopes, &to_string/1))
      end

    # Extension point for Permit integration
    claims = Hooks.enrich_claims(claims, user)

    {:ok, claims}
  end

  def build_claims(claims, %OAuthClient{web_property_id: web_property_id} = client, _opts)
      when is_binary(web_property_id) do
    scope = OAuthClient.rum_session_summary_scope()

    claims =
      claims
      |> Map.put("typ", @rum_session_summary_token_type)
      |> Map.put("client_id", to_string(client.id))
      |> Map.put("web_property_id", to_string(web_property_id))
      |> Map.put("secret_version", client.secret_version || 1)
      |> Map.put("scope", scope)
      |> Map.put("scopes", [scope])

    {:ok, claims}
  end

  def build_claims(claims, %OAuthClient{web_property_id: nil, scopes: [@docs_search_scope]} = client, _opts) do
    claims =
      claims
      |> Map.put("typ", @docs_search_token_type)
      |> Map.put("client_id", to_string(client.id))
      |> Map.put("secret_version", client.secret_version || 1)
      |> Map.put("scope", @docs_search_scope)
      |> Map.put("scopes", [@docs_search_scope])

    {:ok, claims}
  end

  def build_claims(claims, _resource, _opts), do: {:ok, claims}

  @doc """
  Verifies claims after token decode.

  Performs additional validation:
  - Checks token type matches expected type (if specified)
  - Validates scopes for API tokens
  - Checks if token has been revoked
  - Checks if all user tokens have been revoked
  - Checks that the authorization grant behind the token, if any, is active
  - Checks that the OAuth client behind a client-credentials token is active
  """
  @impl Guardian
  def verify_claims(claims, opts) do
    expected_type = Keyword.get(opts, :token_type)

    with :ok <- verify_token_type(claims, expected_type),
         :ok <- verify_not_revoked(claims),
         :ok <- verify_grant(claims),
         :ok <- verify_client(claims) do
      {:ok, claims}
    end
  end

  # Tokens issued under an authorization grant die with it, on every path that
  # verifies a token, rather than living on until they expire. A grant that
  # cannot be read refuses the token too, but is not reported as revoked.
  defp verify_grant(%{"grant_id" => grant_id}) when is_binary(grant_id) do
    case McpOAuthGrant.get_by_id(grant_id, actor: SystemActor.system(:oauth_token)) do
      {:ok, %McpOAuthGrant{revoked_at: nil}} -> :ok
      {:ok, _revoked_or_missing} -> {:error, :grant_revoked}
      {:error, error} -> if grant_missing?(error), do: {:error, :grant_revoked}, else: {:error, :grant_unavailable}
    end
  end

  defp verify_grant(%{"grant_id" => _malformed}), do: {:error, :grant_revoked}

  defp verify_grant(_claims), do: :ok

  defp grant_missing?(%Ash.Error.Query.NotFound{}), do: true
  defp grant_missing?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &grant_missing?/1)
  defp grant_missing?(_error), do: false

  # An API token bought with a client's credentials is good only while the client
  # could still buy one. The client of a grant is no `OAuthClient`; its tokens end
  # with the grant. A client that cannot be read refuses the token too, but is not
  # reported as revoked.
  defp verify_client(%{"grant_id" => _grant_id}), do: :ok

  defp verify_client(%{"typ" => "api", "client_id" => client_id}) when is_binary(client_id) do
    case OAuthClient.get_by_id(client_id, actor: SystemActor.system(:oauth_token), not_found_error?: false) do
      {:ok, %OAuthClient{enabled: true, revoked_at: nil, expires_at: expires_at}} -> verify_client_expiry(expires_at)
      {:ok, _ended_or_missing} -> {:error, :client_revoked}
      {:error, _reason} -> {:error, :client_unavailable}
    end
  end

  defp verify_client(_claims), do: :ok

  defp verify_client_expiry(nil), do: :ok

  defp verify_client_expiry(expires_at) do
    if DateTime.after?(expires_at, DateTime.utc_now()), do: :ok, else: {:error, :client_revoked}
  end

  @default_allowed_token_types ~w(access api)

  defp verify_token_type(claims, nil) do
    if Map.get(claims, "typ") in @default_allowed_token_types do
      :ok
    else
      {:error, :invalid_token_type}
    end
  end

  defp verify_token_type(claims, expected_type) do
    if Map.get(claims, "typ") == expected_type do
      :ok
    else
      {:error, :invalid_token_type}
    end
  end

  defp verify_not_revoked(claims) do
    jti = Map.get(claims, "jti")
    sub = Map.get(claims, "sub")
    iat = Map.get(claims, "iat")

    # Check if this specific token is revoked, then check user-wide revocation
    with :ok <- TokenRevocation.check_revoked(jti) do
      check_user_revocation(sub, iat)
    end
  end

  defp check_user_revocation("user:" <> user_id, iat) when not is_nil(iat) do
    TokenRevocation.check_user_revoked(user_id, iat)
  end

  defp check_user_revocation(_, _), do: :ok

  @doc """
  Called after a token is generated.

  This hook can be used for audit logging or Permit sync.
  """
  @impl Guardian
  def after_encode_and_sign(resource, claims, token, _opts) do
    Hooks.on_token_generated(resource, token, claims)
    {:ok, token}
  end

  # Token Generation Helpers

  @doc "The claims that mark a token as one from a sign-in with a password."
  @spec password_claims() :: map()
  def password_claims, do: @password_claims

  def passkey_claims, do: %{"service_radar_auth_method" => "passkey"}

  @doc """
  Creates an access token for a user, with `:claims` in addition to the usual ones.

  Returns `{:ok, token, claims}` on success.
  """
  def create_access_token(user, opts \\ []) do
    {claims, opts} = Keyword.pop(opts, :claims, %{})
    opts = Keyword.merge([token_type: "access", ttl: access_token_ttl()], opts)
    encode_and_sign(user, claims, opts)
  end

  @doc """
  Creates a refresh token for a user, with `:claims` in addition to the usual ones.

  Returns `{:ok, token, claims}` on success.
  """
  def create_refresh_token(user, opts \\ []) do
    {claims, opts} = Keyword.pop(opts, :claims, %{})
    opts = Keyword.merge([token_type: "refresh", ttl: refresh_token_ttl()], opts)
    encode_and_sign(user, claims, opts)
  end

  @doc """
  Creates an API token for client credentials.

  Options:
  - `:scopes` - List of scopes (e.g., [:read, :write])
  - `:ttl` - Token lifetime (default: 1 hour)

  Returns `{:ok, token, claims}` on success.
  """
  def create_api_token(user, opts \\ []) do
    scopes = Keyword.get(opts, :scopes, [:read])
    ttl = Keyword.get(opts, :ttl, @default_api_token_ttl)
    extra = Keyword.get(opts, :claims, %{})

    encode_and_sign(user, extra, token_type: "api", scopes: scopes, ttl: ttl)
  end

  @doc """
  Creates a narrow, non-user bearer token for a web-property-bound
  `rum.session_summary` OAuth client.

  Uses the dedicated `typ: "rum_session_summary"` token type and
  `sub: "oauth_client:<id>"` subject so `verify_token/1,2` (used by `/mcp`,
  `/api/query`, `/api/srql/*`, and every other API route) rejects it before any
  RBAC or scope check runs.
  """
  def create_rum_session_summary_token(%OAuthClient{web_property_id: web_property_id} = client, opts \\ [])
      when is_binary(web_property_id) do
    ttl = Keyword.get(opts, :ttl, @default_api_token_ttl)
    encode_and_sign(client, %{}, token_type: @rum_session_summary_token_type, ttl: ttl)
  end

  @doc """
  Verifies a `rum_session_summary` bearer token and returns its claims.
  """
  def verify_rum_session_summary_token(token) when is_binary(token) do
    decode_and_verify(token, %{}, token_type: @rum_session_summary_token_type)
  end

  @doc """
  Creates a narrow, non-user bearer token for a dedicated `docs.search`
  OAuth client.

  Uses the dedicated `typ: "docs_search"` token type and
  `sub: "oauth_client:<id>"` subject so `verify_token/1,2` (used by `/mcp`,
  `/api/query`, `/api/srql/*`, and every other API route) rejects it before any
  RBAC or scope check runs.
  """
  def create_docs_search_token(%OAuthClient{web_property_id: nil, scopes: [@docs_search_scope]} = client, opts \\ []) do
    ttl = Keyword.get(opts, :ttl, @default_api_token_ttl)
    encode_and_sign(client, %{}, token_type: @docs_search_token_type, ttl: ttl)
  end

  @doc """
  Verifies a `docs_search` bearer token and returns its claims.
  """
  def verify_docs_search_token(token) when is_binary(token) do
    decode_and_verify(token, %{}, token_type: @docs_search_token_type)
  end

  @doc """
  Verifies a token and returns the user.

  Options:
  - `:token_type` - Expected token type ("access", "refresh", "api")

  Returns `{:ok, user, claims}` on success.
  """
  def verify_token(token, opts \\ []) do
    with {:ok, claims} <- decode_and_verify(token, %{}, opts),
         {:ok, user} <- resource_from_claims(claims),
         :ok <- verify_local_sign_in(claims, user) do
      {:ok, user, claims}
    end
  end

  # Settings that cannot be read end nothing.
  defp verify_local_sign_in(%{"service_radar_auth_method" => "password"}, user) do
    rule = Application.fetch_env!(:serviceradar_web_ng, :oauth_local_login_rule)
    if rule.decide(user, rule.settings()) == :deny, do: {:error, :local_login_denied}, else: :ok
  end

  defp verify_local_sign_in(%{"service_radar_auth_method" => "passkey"}, user) do
    case Passkeys.decide(user) do
      :allow -> :ok
      :deny -> {:error, :local_login_denied}
      :undecided -> {:error, :revocation_unavailable}
    end
  end

  defp verify_local_sign_in(_claims, _user), do: :ok

  @doc """
  Revokes a Guardian token by verifying its signature and claims and recording
  its `jti` in `TokenRevocation`.

  Options:
  - `:token_type` - Expected token type (e.g., `"refresh"` when revoking a refresh token)
  - `:reason` - Revocation reason atom (defaults to `:user_logout`)
  """
  def revoke_token(token, opts \\ []) when is_binary(token) do
    reason = Keyword.get(opts, :reason, :user_logout)
    verify_opts = Keyword.take(opts, [:token_type])

    with {:ok, claims} <- decode_and_verify(token, %{}, verify_opts),
         jti when is_binary(jti) and jti != "" <- Map.get(claims, "jti") do
      TokenRevocation.revoke_token(jti,
        reason: reason,
        user_id: user_id_from_claims(claims),
        ttl: token_revocation_ttl(claims)
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_jti}
    end
  end

  @doc """
  Extracts scopes from token claims.

  Returns a list of atoms representing the token's scopes.
  """
  def get_scopes(claims) do
    claims
    |> Map.get("scopes", [])
    |> Enum.map(&String.to_existing_atom/1)
  rescue
    ArgumentError -> []
  end

  @doc """
  Checks if claims include a specific scope.
  """
  def has_scope?(claims, scope) when is_atom(scope) do
    scope in get_scopes(claims)
  end

  def has_scope?(claims, scope) when is_binary(scope) do
    scope in Map.get(claims, "scopes", [])
  end

  defp access_token_ttl do
    {session_idle_timeout_seconds(), :second}
  end

  defp token_revocation_ttl(claims) do
    now = System.system_time(:second)

    case Map.get(claims, "exp") do
      exp when is_integer(exp) and exp > now -> (exp - now) * 1000
      _ -> 1_000
    end
  end

  defp user_id_from_claims(%{"sub" => "user:" <> id}), do: id
  defp user_id_from_claims(_claims), do: nil

  defp refresh_token_ttl do
    {session_absolute_timeout_seconds(), :second}
  end

  defp session_idle_timeout_seconds do
    Keyword.get(session_config(), :idle_timeout_seconds, @default_idle_timeout_seconds)
  end

  @doc "Absolute limit of a browser session in seconds."
  @spec session_absolute_timeout_seconds() :: pos_integer()
  def session_absolute_timeout_seconds do
    Keyword.get(session_config(), :absolute_timeout_seconds, @default_absolute_timeout_seconds)
  end

  defp session_config do
    Application.get_env(:serviceradar_web_ng, :session, [])
  end
end

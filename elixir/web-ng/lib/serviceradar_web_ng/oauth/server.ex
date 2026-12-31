defmodule ServiceRadarWebNG.OAuth.Server do
  @moduledoc """
  Issues authorization codes, access tokens and rotating refresh tokens to the
  first-party clients in `ServiceRadarWebNG.OAuth.Client`.

  Code exchange and refresh decide and write under the grant's row lock, so
  concurrent requests cannot each obtain a usable refresh token.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Audit
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.Grants
  alias ServiceRadarWebNG.OAuth.IdPSession
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.RedirectURI
  alias ServiceRadarWebNG.OAuth.RefreshRotation
  alias ServiceRadarWebNG.OAuth.SessionApproval
  alias ServiceRadarWebNG.OAuth.SessionLimits
  alias ServiceRadarWebNG.OAuth.SignInRule

  require Logger

  @actor SystemActor.system(:oauth_token)

  # How long a refresh waits for another one that is asking the identity provider.
  @idp_wait_ms 250
  @idp_waits 20

  @type token_error ::
          :invalid_client | :invalid_grant | :invalid_request | :client_disabled | :temporarily_unavailable

  @doc "Whether the user may authorize the client at all."
  @spec permitted?(User.t(), Client.t()) :: boolean()
  def permitted?(_user, %Client{permission: nil}), do: true
  def permitted?(user, %Client{permission: permission}), do: RBAC.has_permission?(user, permission)

  @doc """
  Records consent and returns the redirect that carries the code to the client.

  `consent: :remembered` marks an authorization that skipped the consent page.
  """
  @spec complete_authorization(User.t(), map(), map(), keyword()) ::
          {:ok, McpOAuthGrant.t(), String.t()} | {:error, term()}
  def complete_authorization(%User{} = user, request, idp, opts \\ []) when is_map(request) and is_map(idp) do
    with {:ok, client} <- fetch_client(request["client_id"]),
         :ok <- ensure_permitted(user, client),
         {:ok, {grant, code}} <- open_with_code(user, client, request, idp, opts) do
      Audit.authorize_approved(
        actor_id: user.id,
        client_id: client.id,
        grant_id: grant.id,
        scope: request["scope"],
        idp_sid: idp[:idp_sid],
        route: "/oauth/consent"
      )

      {:ok, grant, RedirectURI.append_query(request["redirect_uri"], %{"code" => code, "state" => request["state"]})}
    end
  end

  # The grant and its code commit together: a code that cannot be stored must not
  # leave the installation's earlier sign-in closed.
  defp open_with_code(user, client, request, idp, opts) do
    SessionApproval.run(user, idp, Grants.resources(), fn user ->
      with {:ok, grant} <- Grants.open(user, client, request, idp, opts),
           {:ok, code} <- issue_code(grant, request) do
        {grant, code}
      end
    end)
  end

  @spec exchange_code(map()) :: {:ok, map()} | {:error, token_error()}
  def exchange_code(params) do
    with {:ok, client} <- fetch_client(params["client_id"]),
         {:ok, plaintext} <- require_binary(params["code"]),
         {:ok, _} <- require_binary(params["redirect_uri"]),
         {:ok, _} <- require_binary(params["code_verifier"]),
         {:ok, code} <- fetch_code(plaintext),
         {:ok, grant} <- active_grant(code.grant_id),
         {:ok, client} <- current_limits(client) do
      settings = SignInRule.settings(grant)

      fn -> exchange_locked(client, settings, code.grant_id, plaintext, params) end
      |> Grants.transact()
      |> finish(&Audit.token_issued/1)
    end
  end

  @spec refresh(map()) :: {:ok, map()} | {:error, token_error()}
  def refresh(params) do
    with {:ok, plaintext} <- require_binary(params["refresh_token"]),
         {:ok, token} <- fetch_refresh(plaintext),
         {:ok, client} <- refresh_client(token, params["client_id"]),
         {:ok, grant} <- active_grant(token.grant_id),
         {:ok, client} <- current_limits(client),
         :ok <- ensure_unexpired(client, grant, token),
         :ok <- ensure_idp_session(token, grant) do
      settings = SignInRule.settings(grant)

      fn -> refresh_locked(client, settings, grant.id, plaintext) end
      |> Grants.transact()
      |> finish(&Audit.refreshed/1)
    end
  end

  @doc """
  The grant a refresh token was issued under, spent or not. One indexed read that
  decides nothing: it names whose limit a refresh counts against.
  """
  @spec known_refresh(term()) :: {:ok, Ecto.UUID.t()} | {:error, token_error()}
  def known_refresh(plaintext) do
    with {:ok, plaintext} <- require_binary(plaintext),
         {:ok, token} <- fetch_refresh(plaintext),
         do: {:ok, token.grant_id}
  end

  @doc "The digest of an authorization code this server issued, used or not."
  @spec known_code(term()) :: {:ok, String.t()} | {:error, token_error()}
  def known_code(plaintext) do
    with {:ok, plaintext} <- require_binary(plaintext),
         {:ok, code} <- fetch_code(plaintext),
         do: {:ok, code.code_hash}
  end

  @doc """
  The grant that RFC 7009 revocation by refresh or access token ends.

  An unknown token, or one issued to another client, is not an error: it has none.
  """
  @spec revocable_grant(map()) :: {:ok, McpOAuthGrant.t() | nil} | {:error, token_error()}
  def revocable_grant(params) do
    with {:ok, client} <- Client.fetch(params["client_id"]),
         {:ok, plaintext} <- require_binary(params["token"]) do
      case grant_for_token(plaintext) do
        {:ok, %McpOAuthGrant{} = grant} when grant.client_id == client.id -> {:ok, grant}
        {:error, :temporarily_unavailable} = error -> error
        _ -> {:ok, nil}
      end
    else
      :error -> {:error, :invalid_client}
      {:error, _} = error -> error
    end
  end

  @doc "Ends a sign-in. `audit` overrides what is recorded about who ended it, and where."
  @spec revoke_grant(McpOAuthGrant.t(), keyword()) :: :ok | {:error, :temporarily_unavailable}
  def revoke_grant(%McpOAuthGrant{} = grant, audit \\ []) do
    with {:error, reason} <- Grants.revoke(grant, audit), do: unavailable(reason)
  end

  @spec revoke_by_idp_sid(term(), term()) :: :ok | {:error, :temporarily_unavailable}
  def revoke_by_idp_sid(iss, sid) do
    with {:error, reason} <- Grants.revoke_by_idp_sid(iss, sid), do: unavailable(reason)
  end

  # Inside these transactions a refusal is an ordinary value, so writes that go
  # with it (ending a reused family) commit. `{:error, _}` rolls back.

  defp exchange_locked(client, settings, grant_id, plaintext, params) do
    with {:ok, grant} <- Grants.lock(grant_id),
         {:ok, code} <- McpOAuthCode.get_by_code_hash(OAuth.sha256_hex(plaintext), actor: @actor) do
      if usable?(grant) and code_matches?(code, client, params) do
        with {:ok, _} <- McpOAuthCode.consume(code, actor: @actor) do
          issue(client, settings, grant, Ecto.UUID.generate())
        end
      else
        {:refused, :invalid_grant}
      end
    end
  end

  defp refresh_locked(client, settings, grant_id, plaintext) do
    with {:ok, grant} <- Grants.lock(grant_id),
         {:ok, token} <- McpOAuthRefreshToken.get_by_token_hash(OAuth.sha256_hex(plaintext), actor: @actor),
         {:ok, successor} <- fetch_successor(token) do
      if usable?(grant) do
        %{token | expires_at: SessionLimits.token_expires_at(client, grant, token)}
        |> RefreshRotation.decide(successor, DateTime.utc_now(), client.refresh_retry_seconds)
        |> apply_decision(client, settings, grant, token)
      else
        {:refused, :invalid_grant}
      end
    end
  end

  defp apply_decision(:rotate, client, settings, grant, token) do
    issue(client, settings, grant, token.family_id, fn new ->
      revoke_refresh(token, %{replaced_by_id: new.id})
    end)
  end

  defp apply_decision({:retry, successor}, client, settings, grant, token) do
    issue(client, settings, grant, token.family_id, fn new ->
      with :ok <- revoke_refresh(successor, %{}),
           {:ok, _} <- McpOAuthRefreshToken.replace_successor(token, %{replaced_by_id: new.id}, actor: @actor) do
        :ok
      end
    end)
  end

  defp apply_decision(:expired, _client, _settings, _grant, _token), do: {:refused, :invalid_grant}

  defp apply_decision(:reuse, client, _settings, grant, token) do
    with :ok <- end_family(client, grant, token), do: {:reused, grant}
  end

  # One grant is one sign-in for a per-installation client, so reuse ends the
  # grant and with it the unexpired access tokens. An MCP grant is shared by
  # several clients, so only the reused family ends.
  defp end_family(%Client{per_installation?: true}, grant, _token), do: end_grant(grant)

  defp end_family(_client, _grant, token) do
    Grants.revoke_tokens(family_id: token.family_id)
  end

  defp end_grant(grant) do
    case Grants.revoke_locked(grant.id) do
      {:error, _} = error -> error
      _revoked -> :ok
    end
  end

  # A sign-in with a password goes on only while the account may still sign in
  # with one. Settings that cannot be read leave the grant and its tokens as they
  # are, and the client tries again.
  defp issue(client, settings, grant, family_id, spend \\ nil) do
    with {:ok, user} <- User.get_by_id(grant.user_id, actor: @actor) do
      case SignInRule.grant(grant, user, settings) do
        :allow -> issue_to(user, client, grant, family_id, spend)
        :deny -> with :ok <- end_grant(grant), do: {:denied, grant}
        :undecided -> {:error, :sign_in_settings_unavailable}
      end
    end
  end

  # `spend` retires the refresh token being exchanged. Only a code exchange has
  # none, and only it may answer with an access token alone: a refresh token that
  # still works after use would escape rotation and reuse detection.
  #
  # Both lifetimes come from one clock reading taken after the user is loaded and
  # just before signing, so a sign-in with no whole second left is refused
  # before anything is written.
  defp issue_to(user, client, grant, family_id, spend) do
    now = DateTime.utc_now()
    access = client |> SessionLimits.absolute_deadline(grant) |> SessionLimits.access_expiry(now)

    case {SessionLimits.refresh_expires_at(client, grant, now), access} do
      {{:ok, expires_at}, {:ok, expiry, expires_in}} ->
        with {:ok, response} <- access_response(user, grant, expiry, expires_in),
             {:ok, plaintext, new} <- insert_refresh(grant, family_id, expires_at),
             :ok <- if(spend, do: spend.(new), else: :ok) do
          {:issued, grant, Map.put(response, :refresh_token, plaintext)}
        end

      {:not_refreshable, {:ok, expiry, expires_in}} when is_nil(spend) ->
        with {:ok, response} <- access_response(user, grant, expiry, expires_in), do: {:issued, grant, response}

      _not_refreshable_or_expired ->
        {:refused, :invalid_grant}
    end
  end

  defp access_response(user, grant, expiry, expires_in) do
    with {:ok, access, _claims} <- mint_access(user, grant, expiry),
         {:ok, _} <- McpOAuthGrant.touch(grant, actor: @actor) do
      {:ok, %{access_token: access, token_type: "Bearer", expires_in: expires_in, scope: grant.scope}}
    end
  end

  # `grant_id` lets `Auth.Guardian` reject the token as soon as the grant is revoked.
  defp mint_access(user, grant, expiry) do
    Guardian.create_api_token(user,
      scopes: String.split(grant.scope),
      claims: %{
        "client_id" => grant.client_id,
        "scope" => grant.scope,
        "grant_id" => grant.id,
        "exp" => expiry
      }
    )
  end

  defp finish({:ok, {:issued, grant, response}}, audit) do
    audit.(actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id, scope: grant.scope)
    {:ok, response}
  end

  defp finish({:ok, {:reused, grant}}, _audit) do
    Audit.refresh_reuse(actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id)
    {:error, :invalid_grant}
  end

  defp finish({:ok, {:denied, grant}}, _audit) do
    audit = [actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id]
    Audit.grant_revoked([error: "local_login_denied"] ++ audit)
    {:error, :invalid_grant}
  end

  defp finish({:ok, {:refused, reason}}, _audit), do: {:error, reason}
  defp finish({:error, reason}, _audit), do: unavailable(reason)

  # A failed write is not the client's fault: answering `invalid_grant` would
  # make an app discard a session that still works.
  defp unavailable(reason) do
    kind = if is_exception(reason), do: inspect(reason.__struct__), else: "unexpected error"
    Logger.error("OAuth token request failed: #{kind}")
    {:error, :temporarily_unavailable}
  end

  defp issue_code(grant, request) do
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

  defp insert_refresh(grant, family_id, expires_at) do
    plaintext = OAuth.random_token()

    attrs = %{
      family_id: family_id,
      grant_id: grant.id,
      user_id: grant.user_id,
      client_id: grant.client_id,
      token_hash: OAuth.sha256_hex(plaintext),
      scope: grant.scope,
      expires_at: expires_at
    }

    with {:ok, token} <- McpOAuthRefreshToken.create(attrs, actor: @actor), do: {:ok, plaintext, token}
  end

  defp revoke_refresh(token, attrs) do
    with {:ok, _} <- McpOAuthRefreshToken.revoke(token, attrs, actor: @actor), do: :ok
  end

  defp fetch_successor(%McpOAuthRefreshToken{replaced_by_id: nil}), do: {:ok, nil}
  defp fetch_successor(%McpOAuthRefreshToken{replaced_by_id: id}), do: McpOAuthRefreshToken.get_by_id(id, actor: @actor)

  defp usable?(%McpOAuthGrant{revoked_at: nil}), do: true
  defp usable?(_grant), do: false

  defp code_matches?(code, client, params) do
    is_nil(code.consumed_at) and DateTime.after?(code.expires_at, DateTime.utc_now()) and
      code.client_id == client.id and code.redirect_uri == params["redirect_uri"] and
      Client.redirect_allowed?(client, code.redirect_uri) and
      Pkce.valid_s256?(params["code_verifier"], code.code_challenge)
  end

  # The identity provider is asked outside the transaction: a slow provider must
  # not hold a row lock. A spent token skips the question, because the answer is
  # already decided or belongs to a retry whose first attempt asked it.
  defp ensure_idp_session(%McpOAuthRefreshToken{revoked_at: revoked_at}, _grant) when not is_nil(revoked_at), do: :ok
  defp ensure_idp_session(_token, %McpOAuthGrant{auth_method: method}) when method in [:password, :gateway], do: :ok

  defp ensure_idp_session(token, grant) do
    if SessionLimits.verifiable?(grant), do: lease_idp_session(token, grant.id, @idp_waits), else: :ok
  end

  # Many providers accept a refresh token once, and refuse the whole session when
  # it comes back. A retry that overlaps its first attempt therefore waits, then
  # finds the token spent or the new IdP token stored.
  defp lease_idp_session(token, grant_id, waits) do
    case Grants.lease_idp_check(grant_id) do
      {:ok, {:leased, grant}} ->
        finish_idp_check(grant, leased_answer(token, grant))

      {:ok, :busy} when waits > 0 ->
        Process.sleep(@idp_wait_ms)
        lease_idp_session(token, grant_id, waits - 1)

      {:ok, :busy} ->
        {:error, :temporarily_unavailable}

      {:ok, :ended} ->
        {:error, :invalid_grant}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  # Once the lease is held, every way out finishes the check or gives the lease
  # back, so a failure here never blocks the next refresh until it expires.
  defp leased_answer(token, grant) do
    case McpOAuthRefreshToken.get_by_id(token.id, actor: @actor) do
      {:ok, %McpOAuthRefreshToken{revoked_at: nil}} -> IdPSession.check(grant)
      {:ok, _spent} -> {:ok, nil}
      {:error, _} -> :unanswered
    end
  catch
    kind, reason ->
      Grants.finish_idp_check(grant, :unanswered)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp finish_idp_check(grant, answer) do
    case Grants.finish_idp_check(grant, answer) do
      {:ok, result} when result in [:verified, :superseded] ->
        :ok

      {:ok, :denied} ->
        audit = [actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id]
        Audit.idp_refresh_denied([idp_sid: grant.idp_sid] ++ audit)
        Audit.grant_revoked(audit)
        {:error, :invalid_grant}

      {:ok, :ended} ->
        {:error, :invalid_grant}

      {:ok, :unanswered} ->
        {:error, :temporarily_unavailable}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  defp grant_for_token(plaintext) do
    case fetch_refresh(plaintext) do
      {:ok, token} ->
        fetch_grant(token.grant_id)

      {:error, :invalid_grant} ->
        case Guardian.decode_and_verify(plaintext, %{}, token_type: "api") do
          {:ok, %{"grant_id" => id}} -> fetch_grant(id)
          {:error, :grant_unavailable} -> {:error, :temporarily_unavailable}
          {:error, :revocation_unavailable} -> {:error, :temporarily_unavailable}
          _unknown -> {:error, :invalid_grant}
        end

      {:error, _} = error ->
        error
    end
  end

  defp active_grant(grant_id) do
    case fetch_grant(grant_id) do
      {:ok, %McpOAuthGrant{revoked_at: nil} = grant} -> {:ok, grant}
      {:ok, _revoked} -> {:error, :invalid_grant}
      {:error, _} = error -> error
    end
  end

  defp ensure_unexpired(client, grant, %McpOAuthRefreshToken{revoked_at: nil} = token) do
    if DateTime.after?(SessionLimits.token_expires_at(client, grant, token), DateTime.utc_now()),
      do: :ok,
      else: {:error, :invalid_grant}
  end

  defp ensure_unexpired(_client, _grant, _spent), do: :ok

  defp fetch_grant(id), do: id |> McpOAuthGrant.get_by_id(actor: @actor) |> found()

  defp fetch_code(plaintext),
    do: plaintext |> OAuth.sha256_hex() |> McpOAuthCode.get_by_code_hash(actor: @actor) |> found()

  defp fetch_refresh(plaintext),
    do: plaintext |> OAuth.sha256_hex() |> McpOAuthRefreshToken.get_by_token_hash(actor: @actor) |> found()

  # A missing record is the client's mistake. A failed read is not, and answering
  # `invalid_grant` would make an app discard a sign-in that still works.
  defp found({:ok, %_{} = record}), do: {:ok, record}
  defp found({:ok, nil}), do: {:error, :invalid_grant}
  defp found({:error, error}), do: if(not_found?(error), do: {:error, :invalid_grant}, else: unavailable(error))

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  # MCP clients may omit client_id on refresh; the token names its client.
  defp refresh_client(%McpOAuthRefreshToken{client_id: id}, id), do: fetch_client(id)
  defp refresh_client(%McpOAuthRefreshToken{client_id: "serviceradar-mcp" = id}, nil), do: fetch_client(id)
  defp refresh_client(_token, _client_id), do: {:error, :invalid_grant}

  defp fetch_client(id) do
    case Client.fetch(id) do
      {:ok, client} -> if Client.enabled?(client), do: {:ok, client}, else: {:error, :client_disabled}
      :error -> {:error, :invalid_client}
    end
  end

  # Without the limits nothing may be issued. The app keeps its refresh token and
  # tries again.
  defp current_limits(client) do
    with {:error, reason} <- SessionLimits.put_current(client), do: unavailable(reason)
  end

  defp ensure_permitted(user, client) do
    if permitted?(user, client), do: :ok, else: {:error, :forbidden}
  end

  defp require_binary(value) when is_binary(value) and value != "", do: {:ok, value}
  defp require_binary(_value), do: {:error, :invalid_request}
end

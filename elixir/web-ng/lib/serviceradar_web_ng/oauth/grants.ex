defmodule ServiceRadarWebNG.OAuth.Grants do
  @moduledoc """
  Opens, locks and revokes authorization grants.

  An MCP grant is shared by all of a user's MCP clients and re-bound on each
  authorization. Passwords, passkeys and provider logins have different
  renewal policies. Changing between them ends the old grant so existing
  refresh tokens cannot inherit a different policy.

  A per-installation client gets a new grant on each sign-in, which replaces that
  installation's previous one, so one grant is one sign-in.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadar.Identity.OAuthIdpTokenClaim
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Audit
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.SessionLimits
  alias ServiceRadarWebNG.OAuth.SignInRule

  @actor SystemActor.system(:oauth_token)
  # Longer than the identity provider request can take. It only matters when the
  # process holding the lease dies.
  @idp_check_seconds 60
  @idp_keys [:auth_method, :idp_iss, :idp_sid, :idp_refresh_token]

  @spec active?(User.t(), String.t()) :: boolean()
  def active?(user, client_id) when is_binary(client_id) do
    match?(
      {:ok, %McpOAuthGrant{}},
      McpOAuthGrant.active_for(user.id, client_id, actor: @actor, not_found_error?: false)
    )
  end

  def active?(_user, _client_id), do: false

  @doc """
  Whether `user` may try to skip the consent page for `request`: the client
  remembers consent and the user holds an active grant for it. `open/5` with
  `consent: :remembered` still refuses a request already used, which then waits
  for a click.
  """
  @spec may_skip_consent?(User.t(), Client.t(), map()) :: boolean()
  def may_skip_consent?(user, %Client{remember_consent?: true} = client, %{}), do: active?(user, client.id)

  def may_skip_consent?(_user, _client, _request), do: false

  @doc """
  Records the user's consent to `request`, a validated authorization request.

  Runs inside a transaction the caller owns, so a failure after this rolls the
  replacement of an installation's earlier grant back. For a per-installation
  client, a request whose code the client has already exchanged is refused with
  `{:refused, :already_completed}`: the browser keeps a finished request, and
  approving it again would replace a sign-in the app is using with one it never
  gets. That check holds the installation's lock, so an exchange cannot finish
  between the check and the replacement. A shared grant replaces no sign-in, so
  an MCP client may authorize again with a challenge it has used before, unless
  the consent page was skipped (`consent: :remembered`): then a used request is
  refused under the grant's lock, so the user approves it with a click. A
  skipped page without an active grant to remember is refused with
  `{:refused, :consent_required}` and creates none.

  The IdP refresh token of the login goes to this grant only if no other grant
  has taken it. Otherwise the grant gets none.
  """
  @spec open(User.t(), Client.t(), map(), map(), keyword()) ::
          {:ok, McpOAuthGrant.t()} | {:refused, :already_completed | :consent_required} | {:error, term()}
  def open(user, client, request, idp, opts \\ [])

  def open(user, %Client{per_installation?: true} = client, request, idp, _opts) do
    idp = for_client(idp, client)

    attrs =
      user
      |> new_attrs(client, request, idp)
      |> Map.merge(%{installation_id: request["installation_id"], device_name: request["device_name"]})

    with {:ok, previous} <- lock_installation(attrs),
         :ok <- ensure_not_completed(user, client, request),
         :ok <- close(previous),
         {:ok, attrs} <- claim_idp_token(attrs) do
      McpOAuthGrant.create(attrs, actor: @actor)
    end
  end

  def open(user, %Client{} = client, request, idp, opts) do
    with {:ok, active} <- lock_active(user, client),
         :ok <- ensure_consented(active, user, client, request, opts),
         {:ok, active} <- end_other_kind(active, user, idp),
         {:ok, idp} <- idp |> for_client(client) |> claim_idp_token() do
      case active do
        %McpOAuthGrant{} = grant -> with {:ok, rebound} <- rebind(grant, idp), do: end_refresh(client, rebound)
        nil -> user |> new_attrs(client, request, idp) |> McpOAuthGrant.create(actor: @actor)
      end
    end
  end

  # A grant belongs to one kind of sign-in. It ends when the other kind follows.
  defp end_other_kind(nil, _user, _idp), do: {:ok, nil}

  defp end_other_kind(%McpOAuthGrant{auth_method: :passkey} = grant, _user, %{auth_method: :passkey}), do: {:ok, grant}

  defp end_other_kind(%McpOAuthGrant{} = grant, _user, %{auth_method: method})
       when method == :passkey or grant.auth_method == :passkey do
    with :ok <- close(grant), do: {:ok, nil}
  end

  defp end_other_kind(%McpOAuthGrant{} = grant, user, idp) do
    if SignInRule.from_password?(grant, user) == (idp[:auth_method] == :password),
      do: {:ok, grant},
      else: with(:ok <- close(grant), do: {:ok, nil})
  end

  defp ensure_consented(active, user, client, request, opts) do
    case {Keyword.get(opts, :consent), active} do
      {:remembered, %McpOAuthGrant{}} -> ensure_not_completed(user, client, request)
      {:remembered, nil} -> {:refused, :consent_required}
      _clicked -> :ok
    end
  end

  defp for_client(%{auth_method: :gateway} = idp, %Client{gateway_auth_method: :oidc}),
    do: Map.merge(idp, %{auth_method: :oidc, idp_refresh_token: nil})

  defp for_client(%{auth_method: :gateway} = idp, %Client{gateway_auth_method: method}), do: %{idp | auth_method: method}

  defp for_client(%{auth_method: :passkey}, _client), do: %{auth_method: :passkey}
  defp for_client(idp, _client), do: idp

  defp lock_active(user, client) do
    with {:ok, %McpOAuthGrant{} = grant} <-
           McpOAuthGrant.active_for(user.id, client.id, actor: @actor, not_found_error?: false),
         {:ok, %McpOAuthGrant{revoked_at: nil} = locked} <- lock(grant.id) do
      {:ok, locked}
    else
      {:error, _} = error -> error
      {:ok, _missing_or_revoked} -> {:ok, nil}
    end
  end

  # A binding this client cannot refresh ends the refresh tokens issued under
  # the earlier one, so a later login that is refreshable again cannot revive them.
  defp end_refresh(client, grant) do
    with :not_refreshable <- SessionLimits.refresh_expires_at(client, grant, DateTime.utc_now()),
         :ok <- revoke_tokens(grant_id: grant.id) do
      {:ok, grant}
    else
      {:error, _} = error -> error
      _refreshable -> {:ok, grant}
    end
  end

  @doc """
  Whether `client` has already exchanged a code issued to `user` for the
  authorization request with `code_challenge`.
  """
  @spec completed?(User.t(), Client.t(), String.t()) :: {:ok, boolean()} | {:error, term()}
  def completed?(user, %Client{} = client, code_challenge) do
    with {:ok, codes} <- McpOAuthCode.completed_requests(user.id, client.id, code_challenge, actor: @actor) do
      {:ok, codes != []}
    end
  end

  defp ensure_not_completed(user, client, request) do
    case completed?(user, client, request["code_challenge"]) do
      {:ok, false} -> :ok
      {:ok, true} -> {:refused, :already_completed}
      {:error, _} = error -> error
    end
  end

  # Count a full browser session lifetime from the claim so the login cookie
  # cannot supply the same token to a second grant after the claim expires.
  defp claim_idp_token(%{idp_refresh_token: token} = attrs) when is_binary(token) and token != "" do
    expires_at = DateTime.shift(DateTime.utc_now(), second: Guardian.session_absolute_timeout_seconds())

    case OAuthIdpTokenClaim.claim(OAuth.sha256_hex(token), expires_at, actor: @actor) do
      {:ok, claim} ->
        if Ash.Resource.get_metadata(claim, :upsert_skipped) == true,
          do: {:ok, %{attrs | idp_refresh_token: nil}},
          else: {:ok, attrs}

      {:error, _} = error ->
        error
    end
  end

  defp claim_idp_token(attrs), do: {:ok, attrs}

  @doc "Reads a grant and holds its row lock until the surrounding transaction ends."
  @spec lock(Ash.UUID.t()) :: {:ok, McpOAuthGrant.t() | nil} | {:error, term()}
  def lock(grant_id) do
    McpOAuthGrant
    |> Ash.Query.for_read(:by_id, %{id: grant_id}, actor: @actor)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: @actor)
  end

  @doc """
  Reserves the grant's identity provider check for the caller.

  The caller ends it with `finish_idp_check/2`. The row lock is not held
  meanwhile, because the provider may be slow.
  """
  @spec lease_idp_check(Ash.UUID.t()) :: {:ok, {:leased, McpOAuthGrant.t()} | :busy | :ended} | {:error, term()}
  def lease_idp_check(grant_id) do
    transact(fn ->
      now = DateTime.utc_now()

      case lock(grant_id) do
        {:ok, %McpOAuthGrant{revoked_at: nil} = grant} ->
          if idp_check_running?(grant, now), do: :busy, else: start_idp_check(grant, now)

        {:ok, _} ->
          :ended

        {:error, _} = error ->
          error
      end
    end)
  end

  defp idp_check_running?(%McpOAuthGrant{idp_check_until: nil}, _now), do: false
  defp idp_check_running?(%McpOAuthGrant{idp_check_until: until}, now), do: DateTime.after?(until, now)

  defp start_idp_check(grant, now) do
    until = DateTime.shift(now, second: @idp_check_seconds)

    with {:ok, _} <- McpOAuthGrant.lease_idp_check(grant, until, actor: @actor) do
      {:leased, %{grant | idp_check_until: until}}
    end
  end

  @doc """
  Applies the identity provider's answer to the check the caller leased.

  `{:ok, token}` keeps the session and stores the provider's next refresh token,
  if it sent one. `:unanswered` releases the lease and keeps the grant. `:error`
  ends the grant. If the user has signed in again
  meanwhile, the answer is about the old session and changes nothing.
  """
  @spec finish_idp_check(McpOAuthGrant.t(), {:ok, String.t() | nil} | :unanswered | :error) ::
          {:ok, :verified | :unanswered | :denied | :superseded | :ended} | {:error, term()}
  def finish_idp_check(%McpOAuthGrant{idp_check_until: lease} = leased, answer) do
    transact(fn ->
      case lock(leased.id) do
        {:ok, %McpOAuthGrant{revoked_at: nil, idp_check_until: ^lease} = grant} -> apply_idp_answer(grant, answer)
        {:ok, %McpOAuthGrant{revoked_at: nil}} -> :superseded
        {:ok, _} -> :ended
        {:error, _} = error -> error
      end
    end)
  end

  defp apply_idp_answer(grant, {:ok, token}) when is_binary(token) and token != "" do
    with {:ok, _} <- McpOAuthGrant.bind_idp_token(grant, %{idp_refresh_token: token}, actor: @actor), do: :verified
  end

  defp apply_idp_answer(grant, {:ok, _}) do
    with {:ok, _} <- McpOAuthGrant.release_idp_check(grant, actor: @actor), do: :verified
  end

  defp apply_idp_answer(grant, :unanswered) do
    with {:ok, _} <- McpOAuthGrant.release_idp_check(grant, actor: @actor), do: :unanswered
  end

  defp apply_idp_answer(grant, :error) do
    with :ok <- close(grant), do: :denied
  end

  @doc """
  Revokes the grant and every refresh token issued under it.

  `audit` overrides what is recorded about who ended it, and where: `:route`
  names the endpoint the record is attributed to.
  """
  @spec revoke(McpOAuthGrant.t(), keyword()) :: :ok | {:error, term()}
  def revoke(%McpOAuthGrant{} = grant, audit \\ []) do
    case transact(fn -> revoke_locked(grant.id) end) do
      {:ok, :revoked} ->
        [actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id]
        |> Keyword.merge(audit)
        |> Audit.grant_revoked()

        :ok

      {:ok, :already_revoked} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Ends the grants bound to an IdP session that the provider logged out.

  The grants are selected under their row locks, so one that a new sign-in has
  meanwhile bound to another session is left alone.
  """
  @spec revoke_by_idp_sid(term(), term()) :: :ok | {:error, term()}
  def revoke_by_idp_sid(iss, sid) when is_binary(iss) and is_binary(sid) do
    fn ->
      with {:ok, grants} <- lock_by_idp_sid(iss, sid),
           :ok <- close_all(grants) do
        {:closed, grants}
      end
    end
    |> transact()
    |> case do
      {:ok, {:closed, grants}} ->
        Enum.each(grants, &audit_logout(&1, sid))

      {:error, _} = error ->
        error
    end
  end

  def revoke_by_idp_sid(_iss, _sid), do: :ok

  @doc "The authorization tables."
  @spec resources() :: [Ash.Resource.t()]
  def resources, do: [McpOAuthGrant, McpOAuthRefreshToken, McpOAuthCode, OAuthIdpTokenClaim]

  @doc "Runs `fun` in one transaction over the authorization tables."
  @spec transact((-> term())) :: {:ok, term()} | {:error, term()}
  def transact(fun), do: NotificationQueue.transact(resources(), fun)

  @doc "Revokes a grant inside a transaction the caller already owns."
  @spec revoke_locked(Ash.UUID.t()) :: :revoked | :already_revoked | {:error, term()}
  def revoke_locked(grant_id) do
    case lock(grant_id) do
      {:ok, %McpOAuthGrant{revoked_at: nil} = grant} ->
        with :ok <- close(grant), do: :revoked

      {:ok, _} ->
        :already_revoked

      {:error, _} = error ->
        error
    end
  end

  defp close(nil), do: :ok

  defp close(%McpOAuthGrant{} = grant) do
    with {:ok, _} <- McpOAuthGrant.revoke(grant, actor: @actor) do
      revoke_tokens(grant_id: grant.id)
    end
  end

  @doc "Revokes the refresh tokens of one grant or one family that are still usable."
  @spec revoke_tokens([grant_id: Ecto.UUID.t()] | [family_id: Ecto.UUID.t()]) :: :ok | {:error, term()}
  def revoke_tokens([{owner, id}] = owned_by) when owner in [:grant_id, :family_id] and is_binary(id) do
    McpOAuthRefreshToken
    |> Ash.Query.for_read(:unrevoked, %{}, actor: @actor)
    |> Ash.Query.do_filter(owned_by)
    |> Ash.read(actor: @actor)
    |> case do
      {:ok, tokens} -> Enum.reduce_while(tokens, :ok, &revoke_token/2)
      {:error, _} = error -> error
    end
  end

  defp revoke_token(token, :ok) do
    case McpOAuthRefreshToken.revoke(token, actor: @actor) do
      {:ok, _} -> {:cont, :ok}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp lock_by_idp_sid(iss, sid) do
    McpOAuthGrant
    |> Ash.Query.for_read(:by_idp_sid, %{idp_iss: iss, idp_sid: sid}, actor: @actor)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(actor: @actor)
  end

  defp close_all(grants) do
    Enum.reduce_while(grants, :ok, fn grant, :ok ->
      case close(grant) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp audit_logout(grant, sid) do
    audit = [actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id] ++ logout_route(grant)
    Audit.grant_revoked(audit)
    Audit.slo_revoked([idp_sid: sid] ++ audit)
  end

  defp logout_route(%McpOAuthGrant{client_id: "serviceradar-mcp"}), do: []
  defp logout_route(_grant), do: [route: "/oauth/backchannel-logout"]

  defp lock_installation(attrs) do
    McpOAuthGrant
    |> Ash.Query.for_read(
      :active_installation,
      Map.take(attrs, [:user_id, :client_id, :installation_id]),
      actor: @actor
    )
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: @actor)
  end

  defp new_attrs(user, client, request, idp) do
    idp
    |> Map.take(@idp_keys)
    |> Map.merge(%{user_id: user.id, client_id: client.id, scope: request["scope"]})
  end

  # The stored IdP token and any check leased on it belong to the session the
  # grant was bound to. A new token, a login naming another session, or a
  # password login replaces both; a login that names no other session and brings
  # no token keeps them.
  defp rebind(grant, idp) do
    attrs = binding(grant, idp)
    token = Map.get(idp, :idp_refresh_token)

    cond do
      is_binary(token) and token != "" ->
        McpOAuthGrant.bind_idp_token(grant, Map.put(attrs, :idp_refresh_token, token), actor: @actor)

      attrs != Map.take(grant, [:auth_method, :idp_iss, :idp_sid]) ->
        McpOAuthGrant.bind_idp_token(grant, Map.put(attrs, :idp_refresh_token, nil), actor: @actor)

      true ->
        {:ok, grant}
    end
  end

  # An issuer or session ID the new login lacks, nil or omitted, keeps the
  # grant's earlier value, as MCP did before: ending that binding would sign out
  # MCP clients that still work.
  defp binding(grant, idp) do
    case Map.get(idp, :auth_method) || grant.auth_method do
      :oidc ->
        %{
          auth_method: :oidc,
          idp_iss: Map.get(idp, :idp_iss) || grant.idp_iss,
          idp_sid: Map.get(idp, :idp_sid) || grant.idp_sid
        }

      method ->
        %{auth_method: method, idp_iss: nil, idp_sid: nil}
    end
  end
end

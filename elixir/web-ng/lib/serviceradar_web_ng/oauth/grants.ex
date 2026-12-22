defmodule ServiceRadarWebNG.OAuth.Grants do
  @moduledoc """
  Opens, locks and revokes authorization grants.

  An MCP grant is shared by all of a user's MCP clients and re-bound on each
  authorization. A per-installation client gets a new grant on each sign-in,
  which replaces that installation's previous one, so one grant is one sign-in.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.OAuth.Audit
  alias ServiceRadarWebNG.OAuth.Client

  @actor SystemActor.system(:oauth_token)
  # Longer than the identity provider request can take. It only matters when the
  # process holding the lease dies.
  @idp_check_seconds 60
  @idp_keys [:auth_method, :idp_iss, :idp_sid, :idp_refresh_token]

  @spec active?(User.t(), String.t()) :: boolean()
  def active?(user, client_id) when is_binary(client_id) do
    match?({:ok, %McpOAuthGrant{}}, McpOAuthGrant.active_for(user.id, client_id, actor: @actor))
  end

  def active?(_user, _client_id), do: false

  @doc "Records the user's consent to `request`, a validated authorization request."
  @spec open(User.t(), Client.t(), map(), map()) :: {:ok, McpOAuthGrant.t()} | {:error, term()}
  def open(user, %Client{per_installation?: true} = client, request, idp) do
    attrs =
      user
      |> new_attrs(client, request, idp)
      |> Map.merge(%{installation_id: request["installation_id"], device_name: request["device_name"]})

    fn ->
      with {:ok, previous} <- lock_installation(attrs),
           :ok <- close(previous),
           {:ok, grant} <- McpOAuthGrant.create(attrs, actor: @actor) do
        {:opened, grant}
      end
    end
    |> transact()
    |> case do
      {:ok, {:opened, grant}} -> {:ok, grant}
      {:error, _} = error -> error
    end
  end

  def open(user, %Client{} = client, request, idp) do
    case McpOAuthGrant.active_for(user.id, client.id, actor: @actor) do
      {:ok, %McpOAuthGrant{} = grant} -> rebind(grant, idp)
      _ -> user |> new_attrs(client, request, idp) |> McpOAuthGrant.create(actor: @actor)
    end
  end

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
  if it sent one. `:error` ends the grant. If the user has signed in again
  meanwhile, the answer is about the old session and changes nothing.
  """
  @spec finish_idp_check(McpOAuthGrant.t(), {:ok, String.t() | nil} | :error) ::
          {:ok, :verified | :denied | :superseded | :ended} | {:error, term()}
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

  defp apply_idp_answer(grant, :error) do
    with :ok <- close(grant), do: :denied
  end

  @doc "Revokes the grant and every refresh token issued under it."
  @spec revoke(McpOAuthGrant.t()) :: :ok | {:error, term()}
  def revoke(%McpOAuthGrant{} = grant) do
    case transact(fn -> revoke_locked(grant.id) end) do
      {:ok, :revoked} ->
        Audit.grant_revoked(actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id)
        :ok

      {:ok, :already_revoked} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @spec revoke_by_idp_sid(term(), term()) :: :ok | {:error, term()}
  def revoke_by_idp_sid(iss, sid) when is_binary(iss) and is_binary(sid) do
    with {:ok, grants} <- McpOAuthGrant.by_idp_sid(iss, sid, actor: @actor) do
      grants
      |> Enum.map(&revoke_for_logout(&1, sid))
      |> Enum.find(:ok, &match?({:error, _}, &1))
    end
  end

  def revoke_by_idp_sid(_iss, _sid), do: :ok

  @doc "Runs `fun` in one transaction over the authorization tables."
  @spec transact((-> term())) :: {:ok, term()} | {:error, term()}
  def transact(fun), do: NotificationQueue.transact([McpOAuthGrant, McpOAuthRefreshToken], fun)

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
    with {:ok, _} <- McpOAuthGrant.revoke(grant, actor: @actor),
         {:ok, tokens} <- McpOAuthRefreshToken.list_by_grant(grant.id, actor: @actor) do
      revoke_tokens(tokens)
    end
  end

  @doc "Revokes the given refresh tokens that are still usable."
  @spec revoke_tokens([McpOAuthRefreshToken.t()]) :: :ok | {:error, term()}
  def revoke_tokens(tokens) do
    tokens
    |> Enum.filter(&is_nil(&1.revoked_at))
    |> Enum.reduce_while(:ok, fn token, :ok ->
      case McpOAuthRefreshToken.revoke(token, actor: @actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp revoke_for_logout(grant, sid) do
    with :ok <- revoke(grant) do
      Audit.slo_revoked(actor_id: grant.user_id, client_id: grant.client_id, grant_id: grant.id, idp_sid: sid)
      :ok
    end
  end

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

  defp rebind(grant, idp) do
    attrs = %{
      auth_method: Map.get(idp, :auth_method, grant.auth_method),
      idp_iss: Map.get(idp, :idp_iss) || grant.idp_iss,
      idp_sid: Map.get(idp, :idp_sid) || grant.idp_sid
    }

    case Map.get(idp, :idp_refresh_token) do
      token when is_binary(token) and token != "" ->
        McpOAuthGrant.bind_idp_token(grant, Map.put(attrs, :idp_refresh_token, token), actor: @actor)

      _ ->
        McpOAuthGrant.bind_idp(grant, attrs, actor: @actor)
    end
  end
end

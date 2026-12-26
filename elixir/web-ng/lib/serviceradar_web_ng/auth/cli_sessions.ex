defmodule ServiceRadarWebNG.Auth.CliSessions do
  @moduledoc """
  CLI session management context for the Settings UI.

  Wraps `ServiceRadar.Identity.CliSession` reads + the revoke flow.
  Revoke flips the metadata row to `:revoked` *and* writes a
  `ServiceRadar.Identity.RevokedToken` entry via
  `ServiceRadarWebNG.Auth.TokenRevocation` so the existing Guardian
  verify hook (`Guardian.verify_not_revoked/1`) rejects the JWT on the
  next API request the holder makes.

  All calls require an actor; the LiveView passes the current scope's
  user. Read paths obey the `cli.session.read_*` policies on the
  resource; revoke obeys `cli.session.revoke_*`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.CliSession
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Auth.TokenRevocation

  require Ash.Query
  require Logger

  @doc """
  Active CLI sessions for the given user.
  """
  @spec list_active_for_user(binary(), keyword()) :: {:ok, [CliSession.t()]} | {:error, term()}
  def list_active_for_user(user_id, opts \\ []) when is_binary(user_id) do
    actor = Keyword.fetch!(opts, :actor)
    CliSession.list_active_by_user(user_id, actor: actor)
  end

  @doc """
  Every CLI session — admin-only via `cli.session.read_any`.
  """
  @spec list_all(keyword()) :: {:ok, [CliSession.t()]} | {:error, term()}
  def list_all(opts) do
    actor = Keyword.fetch!(opts, :actor)
    CliSession.list_all(actor: actor)
  end

  @doc """
  Revoke a single CLI session.

  Flips the metadata row's status + stamps revoked_at/by and writes a
  matching token revocation in one transaction, so the JWT itself is
  rejected on the next API request. An already revoked session keeps its
  original revoked_at/by. Returns the updated `CliSession`
  record, or `{:error, :revocation_unavailable}` when the denylist write
  fails; the metadata change is then rolled back and the revoke can be
  retried.
  """
  @spec revoke(CliSession.t(), keyword()) ::
          {:ok, CliSession.t()} | {:error, :revocation_unavailable | term()}
  def revoke(%CliSession{} = session, opts) do
    actor = Keyword.fetch!(opts, :actor)
    revoked_by = revoked_by_label(actor)

    Repo.transaction(fn ->
      with {:ok, current} <- locked_session(session.jti),
           {:ok, updated} <- mark_revoked(current, revoked_by, actor),
           :ok <- ensure_jti_revoked(updated) do
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp locked_session(jti) do
    actor = SystemActor.system(:cli_sessions)

    CliSession
    |> Ash.Query.for_read(:by_jti, %{jti: jti}, actor: actor)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %CliSession{} = session} -> {:ok, session}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp mark_revoked(%CliSession{status: :revoked} = session, _revoked_by, _actor), do: {:ok, session}

  defp mark_revoked(%CliSession{} = session, revoked_by, actor) do
    CliSession.revoke(session, revoked_by, actor: actor)
  end

  defp ensure_jti_revoked(%CliSession{jti: jti, user_id: user_id, expires_at: expires_at}) do
    ttl_ms = ttl_until_expiry(expires_at)

    case TokenRevocation.revoke_token(jti,
           reason: :cli_session_revoked,
           user_id: user_id,
           ttl: ttl_ms
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "CLI session JWT denylist write failed; revoke rolled back",
          jti: jti,
          user_id: user_id,
          reason: inspect(reason)
        )

        {:error, :revocation_unavailable}
    end
  end

  defp ttl_until_expiry(%DateTime{} = expires_at) do
    diff = DateTime.diff(expires_at, DateTime.utc_now(), :millisecond)
    max(diff, 60_000)
  end

  defp ttl_until_expiry(_), do: 30 * 24 * 60 * 60 * 1000

  defp revoked_by_label(%{id: id}) when is_binary(id), do: id
  defp revoked_by_label(_), do: "system"
end

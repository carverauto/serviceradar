defmodule ServiceRadar.Security.Lockouts do
  @moduledoc """
  Cross-IP lockout trigger and operator-facing API for
  `ServiceRadar.Security.AuthLockout`.

  Auth controllers / LiveViews call `record_failed_login/2` after each
  failed credential exchange. The helper:

    1. Emits a `:login_failed` `SecurityEvent` so the audit stream
       reflects the attempt regardless of whether it crosses the
       lockout threshold.
    2. Counts the actor's failures over the trailing window, in the
       rate limiter at once and in the stored `:login_failed` events,
       which survive a restart. If either count reaches the threshold
       and the actor is not already locked, opens a new `AuthLockout`
       row with a default expiration.

  The threshold and window are those of the `:auth_account_lockout`
  bucket of `ServiceRadar.Security.RateLimiter`; `:threshold` and
  `:window_seconds` in this module's own configuration win over them.

  Every function takes the account as the user typed it and compares it as
  `account_key/1` does.

  All ServiceRadar.Security.Lockouts functions use the SystemActor so
  background lockout writes are properly authorized.
  """

  import Ash.Expr

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Security.SecurityEvent

  require Ash.Query

  @failure_bucket :auth_account_lockout
  @default_lock_seconds 3_600
  # `AuthLockout.actor_id` holds no more.
  @max_key_bytes 128

  @doc """
  Returns the name an account counts under: without surrounding space and in
  lower case, because sign-in ignores both. A name too long for a lockout row
  counts under its digest.

  The database may read "\u0130" as a plain "i", but Elixir lowers it to an "i"
  with a combining dot. Both count as the plain letter.
  """
  @spec account_key(String.t()) :: String.t()
  def account_key(account) when is_binary(account) do
    # The bytes are those of the combining dot, however often it is repeated.
    name =
      account |> String.trim() |> String.downcase() |> String.replace(~r/i(\xCC\x87)+/, "i")

    if byte_size(name) <= @max_key_bytes, do: name, else: "sha256:" <> sha256(name)
  end

  @doc "Returns the digest of `account_key/1`, which limiter state holds in place of the name."
  @spec account_digest(String.t()) :: String.t()
  def account_digest(account) when is_binary(account), do: account |> account_key() |> sha256()

  defp sha256(name), do: Base.encode16(:crypto.hash(:sha256, name), case: :lower)

  @doc """
  Records a failed login and triggers a lockout if the actor has
  crossed the configured threshold.

  `actor_id` is the string identifier (typically `to_string(user.id)`)
  that ties failures to a single account across source IPs. `metadata`
  is folded into the SecurityEvent `details`.
  """
  @spec record_failed_login(String.t(), map()) :: :ok | {:locked, AuthLockout.t()}
  def record_failed_login(actor_id, metadata \\ %{}) when is_binary(actor_id) do
    actor_id = account_key(actor_id)

    Events.record(%{
      kind: :login_failed,
      severity: :warning,
      actor_id: actor_id,
      ip: Map.get(metadata, :ip),
      route: Map.get(metadata, :route),
      details: Map.drop(metadata, [:ip, :route])
    })

    maybe_trigger_lockout(actor_id, metadata)
  end

  @doc """
  Returns the currently-active lockout for `actor_id`, or nil.
  """
  @spec active_lockout(String.t()) :: AuthLockout.t() | nil
  def active_lockout(actor_id) when is_binary(actor_id) do
    actor = SystemActor.system(:lockouts)

    case AuthLockout.get_active_for(account_key(actor_id), actor: actor) do
      {:ok, %AuthLockout{} = row} -> row
      _ -> nil
    end
  end

  @doc """
  Clears (unlocks) `lockout` on behalf of `admin_actor_id`. Records a
  `:lockout_cleared` SecurityEvent. Returns the updated lockout.
  """
  @spec unlock(AuthLockout.t(), String.t(), String.t() | nil) ::
          {:ok, AuthLockout.t()} | {:error, term()}
  def unlock(%AuthLockout{} = lockout, admin_actor_id, reason \\ nil) do
    actor = SystemActor.system(:lockouts)

    result =
      lockout
      |> Ash.Changeset.for_update(:unlock, %{
        cleared_by: admin_actor_id,
        clear_reason: reason
      })
      |> Ash.update(actor: actor)

    case result do
      {:ok, updated} ->
        RateLimiter.clear(@failure_bucket, account_digest(lockout.actor_id))

        Events.record(%{
          kind: :lockout_cleared,
          severity: :info,
          actor_id: lockout.actor_id,
          details: %{"cleared_by" => admin_actor_id, "reason" => reason}
        })

        {:ok, updated}

      other ->
        other
    end
  end

  ## Internals

  defp maybe_trigger_lockout(actor_id, metadata) do
    config = config()
    lock_seconds = Keyword.get(config, :lock_seconds, @default_lock_seconds)

    overrides =
      Enum.flat_map(config, fn
        {:threshold, threshold} -> [limit: threshold]
        {:window_seconds, window_seconds} -> [window_seconds: window_seconds]
        _other -> []
      end)

    {threshold, window_seconds} = RateLimiter.resolve_bucket(@failure_bucket, overrides)

    # Events are stored later, or dropped while their queue is full. The limiter
    # counts at once, so neither a burst nor a flood of other events hides failures.
    # The stored count adds 1 for the failure recorded just now.
    if count_failure(actor_id, threshold, window_seconds) >= threshold or
         recent_failed_login_count(actor_id, window_seconds) + 1 >= threshold do
      lock_if_not_already_locked(actor_id, lock_seconds, metadata)
    else
      :ok
    end
  end

  defp count_failure(actor_id, threshold, window_seconds) do
    key = account_digest(actor_id)
    opts = [limit: threshold, window_seconds: window_seconds]

    :ok = RateLimiter.record(@failure_bucket, key, opts)
    threshold - RateLimiter.remaining(@failure_bucket, key, opts)
  end

  defp recent_failed_login_count(actor_id, window_seconds) do
    actor = SystemActor.system(:lockouts)
    cutoff = DateTime.shift(DateTime.utc_now(), second: -window_seconds)

    case SecurityEvent
         |> Ash.Query.filter(
           expr(kind == :login_failed and actor_id == ^actor_id and occurred_at >= ^cutoff)
         )
         |> Ash.count(actor: actor) do
      {:ok, count} -> count
      _ -> 0
    end
  rescue
    # If SecurityEvent storage is unreachable, fall back to not locking
    # rather than crashing the auth flow.
    _ -> 0
  end

  defp lock_if_not_already_locked(actor_id, lock_seconds, metadata) do
    case active_lockout(actor_id) do
      %AuthLockout{} = existing ->
        {:locked, existing}

      nil ->
        actor = SystemActor.system(:lockouts)
        expires_at = DateTime.shift(DateTime.utc_now(), second: lock_seconds)

        result =
          AuthLockout.lock_actor(
            %{
              actor_id: actor_id,
              reason: "cross_ip_failed_login_threshold",
              locked_by: "system",
              expires_at: expires_at
            },
            actor: actor
          )

        case result do
          {:ok, lockout} ->
            Events.record(%{
              kind: :lockout_triggered,
              severity: :critical,
              actor_id: actor_id,
              ip: Map.get(metadata, :ip),
              route: Map.get(metadata, :route),
              details: %{
                "reason" => "cross_ip_failed_login_threshold",
                "expires_at" => DateTime.to_iso8601(expires_at)
              }
            })

            {:locked, lockout}

          {:error, _} ->
            :ok
        end
    end
  end

  defp config do
    Application.get_env(:serviceradar_core, __MODULE__, [])
  end
end

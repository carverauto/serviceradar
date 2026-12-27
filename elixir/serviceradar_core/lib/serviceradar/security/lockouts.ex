defmodule ServiceRadar.Security.Lockouts do
  @moduledoc """
  Cross-IP lockout trigger and operator-facing API for
  `ServiceRadar.Security.AuthLockout`.

  Auth controllers / LiveViews call `record_failed_login/2` after each
  failed credential exchange. The helper:

    1. Counts the actor's previously stored `:login_failed` events over
       the trailing window (which survive a restart) before queueing the
       new one, so the current failure is counted once.
    2. Emits a `:login_failed` `SecurityEvent` so the audit stream
       reflects the attempt regardless of whether it crosses the
       lockout threshold.
    3. Records the failure in the rate limiter at once and compares both
       the limiter count and the prior stored count plus this failure
       against the threshold. If either reaches the threshold and the
       actor is not already locked, opens a new `AuthLockout` row with
       a default expiration.

  Failures from before the actor's last unlock do not count, and neither do those
  of a known browser (`record_known_browser_failure/2`).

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
  require Logger

  @failure_bucket :auth_account_lockout
  @default_lock_seconds 3_600
  # `AuthLockout.actor_id` holds no more.
  @max_key_bytes 128

  @doc """
  Returns the name an account counts under: without surrounding space and in
  lower case, because sign-in ignores both. A name too long for a lockout row,
  or containing a NUL byte, counts under its digest.

  The database may read "\u0130" as a plain "i", but Elixir lowers it to an "i"
  with a combining dot. Both count as the plain letter.
  """
  @spec account_key(String.t()) :: String.t()
  def account_key(account) when is_binary(account) do
    # The bytes are those of the combining dot, however often it is repeated.
    name =
      account |> String.trim() |> String.downcase() |> String.replace(~r/i(\xCC\x87)+/, "i")

    if byte_size(name) <= @max_key_bytes and not String.contains?(name, <<0>>),
      do: name,
      else: "sha256:" <> sha256(name)
  end

  @doc "Returns the digest of `account_key/1`, which limiter state holds in place of the name."
  @spec account_digest(String.t()) :: String.t()
  def account_digest(account) when is_binary(account), do: account |> account_key() |> sha256()

  defp sha256(name), do: Base.encode16(:crypto.hash(:sha256, name), case: :lower)

  @doc """
  Records a failed login and triggers a lockout if the actor has
  crossed the configured threshold.

  `actor_id` is the account identifier as the user typed it (normalized
  with `account_key/1`) that ties failures to a single account across
  source IPs. `metadata` is folded into the SecurityEvent `details`.
  """
  @spec record_failed_login(String.t(), map()) :: :ok | {:locked, AuthLockout.t()}
  def record_failed_login(actor_id, metadata \\ %{}) when is_binary(actor_id) do
    actor_id = account_key(actor_id)
    {threshold, window_seconds} = failure_limit()

    # Read before this failure is recorded: it is stored at some later moment, and
    # must not be counted both there and as the 1 added below.
    stored = recent_failed_login_count(actor_id, window_seconds)
    record_failure_event(actor_id, metadata)

    # Events are stored later, or dropped while their queue is full. The limiter
    # counts at once, so neither a burst nor a flood of other events hides failures.
    if count_failure(actor_id, threshold, window_seconds) >= threshold or
         stored + 1 >= threshold do
      lock_if_not_already_locked(actor_id, metadata)
    else
      :ok
    end
  end

  @doc """
  Records a failed login of a browser that has its own limit on failures. It is
  visible to administrators and does not count towards a lockout.
  """
  @spec record_known_browser_failure(String.t(), map()) :: :ok
  def record_known_browser_failure(actor_id, metadata \\ %{}) when is_binary(actor_id),
    do: actor_id |> account_key() |> record_failure_event(Map.put(metadata, :known_browser, true))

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
  `:lockout_cleared` SecurityEvent. Returns the updated lockout, or
  `{:error, :not_active}` when the lockout was already cleared or expired,
  including by a concurrent unlock.
  """
  @spec unlock(AuthLockout.t(), String.t(), String.t() | nil) ::
          {:ok, AuthLockout.t()} | {:error, :not_active | term()}
  def unlock(%AuthLockout{} = lockout, admin_actor_id, reason \\ nil) do
    actor = SystemActor.system(:lockouts)

    result =
      lockout
      |> Ash.Changeset.for_update(:unlock, %{
        cleared_by: admin_actor_id,
        clear_reason: reason
      })
      |> Ash.Changeset.filter(
        expr(is_nil(cleared_at) and (is_nil(expires_at) or expires_at > now()))
      )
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

      {:error, error} ->
        if stale?(error), do: {:error, :not_active}, else: {:error, error}
    end
  end

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  defp stale?(_), do: false

  ## Internals

  defp record_failure_event(actor_id, metadata) do
    Events.record(%{
      kind: :login_failed,
      severity: :warning,
      actor_id: actor_id,
      ip: Map.get(metadata, :ip),
      route: Map.get(metadata, :route),
      details: Map.drop(metadata, [:ip, :route])
    })
  end

  defp failure_limit do
    overrides =
      Enum.flat_map(config(), fn
        {:threshold, threshold} -> [limit: threshold]
        {:window_seconds, window_seconds} -> [window_seconds: window_seconds]
        _other -> []
      end)

    RateLimiter.resolve_bucket(@failure_bucket, overrides)
  end

  defp count_failure(actor_id, threshold, window_seconds) do
    key = account_digest(actor_id)
    opts = [limit: threshold, window_seconds: window_seconds]

    :ok = RateLimiter.record(@failure_bucket, key, opts)
    threshold - RateLimiter.remaining(@failure_bucket, key, opts)
  end

  defp recent_failed_login_count(actor_id, window_seconds) do
    actor = SystemActor.system(:lockouts)
    window_start = DateTime.shift(DateTime.utc_now(), second: -window_seconds)
    cutoff = Enum.max([window_start | unlocked_at(actor_id, actor)], DateTime)

    case SecurityEvent
         |> Ash.Query.filter(
           expr(
             kind == :login_failed and actor_id == ^actor_id and occurred_at >= ^cutoff and
               fragment("(? ->> 'known_browser') IS DISTINCT FROM 'true'", details)
           )
         )
         |> Ash.count(actor: actor) do
      {:ok, count} -> count
      {:error, error} -> uncounted(error)
    end
  rescue
    error -> uncounted(error)
  end

  # If the stored failures cannot be read, the limiter's count alone decides,
  # rather than crashing the auth flow.
  defp uncounted(error) do
    Logger.warning("Stored sign-in failures could not be counted: #{Exception.message(error)}")
    0
  end

  # When the account was last unlocked, as a list of at most one time. The stored
  # time has whole seconds, so the next one is the first that is surely later. The
  # limiter still counts the failures in between.
  defp unlocked_at(actor_id, actor) do
    AuthLockout
    |> Ash.Query.filter(expr(actor_id == ^actor_id and not is_nil(cleared_at)))
    |> Ash.Query.sort(cleared_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: actor)
    |> Enum.map(&DateTime.shift(&1.cleared_at, second: 1))
  end

  defp lock_if_not_already_locked(actor_id, metadata) do
    case active_lockout(actor_id) do
      %AuthLockout{} = existing ->
        {:locked, existing}

      nil ->
        actor = SystemActor.system(:lockouts)
        lock_seconds = Keyword.get(config(), :lock_seconds, @default_lock_seconds)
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

defmodule ServiceRadar.Camera.LiveBudget do
  @moduledoc """
  Limits how many live camera sessions one user may hold at once.

  A user's use is the number of distinct live relay sessions they hold an
  unexpired claim on, across all their tabs and devices. A relay session is live
  while it is `requested`, `opening` or `active` and its media lease is current.
  The same camera and profile in two tabs is one session and counts once; a
  session several users watch counts once for each of them. System actors, such
  as the recorder, are not counted.

  A claim ends when its session stops being live, when the viewer closes it
  (`release_reservation/2`) or its socket ends (`release/3`), or when nobody
  renews it. Opening reserves for a minute, long enough for the player to
  connect; the player's socket then takes the claim over with `hold/3` and
  renews it by calling `hold/3` again.

  Admission takes a per-user advisory lock for the rest of the transaction, so
  two opens cannot both take the last slot. A session the user already holds is
  always admitted: lowering the limit stops new sessions, not running ones.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.LiveBudgetSettings
  alias ServiceRadar.Camera.LiveClaim
  alias ServiceRadar.Repo

  require Ash.Query

  @open_holder "open"
  @reservation_ttl_seconds 60
  @hold_ttl_seconds 45
  @live_statuses [:requested, :opening, :active]

  @type viewer :: map() | nil
  @type status :: %{
          limit: pos_integer(),
          in_use: non_neg_integer(),
          available: non_neg_integer()
        }

  @doc "The user's limit and current use."
  @spec status(viewer()) :: {:ok, status()} | {:error, term()}
  def status(viewer) do
    with {:ok, limit} <- limit(),
         {:ok, now} <- db_now(),
         {:ok, held} <- held_sessions(viewer_key(viewer), now) do
      in_use = length(held)
      {:ok, %{limit: limit, in_use: in_use, available: max(limit - in_use, 0)}}
    end
  end

  @doc """
  Runs `fun`, which returns `{:ok, {origin, session}}`, and reserves the session
  for the viewer. `reused_id` is the live session `fun` will return, if known.

  Call it inside the transaction that reserves the relay, so a refusal leaves
  nothing behind.
  """
  @spec reserve(viewer(), Ecto.UUID.t() | nil, (-> {:ok, {atom(), struct()}} | {:error, term()})) ::
          {:ok, {atom(), struct()}} | {:error, term()}
  def reserve(viewer, reused_id, fun) when is_function(fun, 0) do
    if SystemActor.system_actor?(viewer) do
      fun.()
    else
      key = viewer_key(viewer)

      with {:ok, now} <- lock(key),
           :ok <- admit(key, reused_id, now),
           {:ok, {_origin, session}} = result <- fun.(),
           :ok <- claim(key, session.id, @open_holder, now, @reservation_ttl_seconds) do
        result
      end
    end
  end

  @doc """
  Claims the session for one viewer socket, or renews that claim.

  A claim that lapsed is admitted again like a new one, so the result can be
  `{:error, :live_budget_exhausted}` on renewal too.
  """
  @spec hold(viewer(), Ecto.UUID.t(), String.t()) :: :ok | {:error, term()}
  def hold(viewer, session_id, holder) do
    key = viewer_key(viewer)

    fn ->
      with {:ok, now} <- lock(key),
           :ok <- admit(key, session_id, now),
           :ok <- claim(key, session_id, holder, now, @hold_ttl_seconds),
           :ok <- delete(key, session_id, @open_holder) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, :ok} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Ends one socket's claim."
  @spec release(viewer(), Ecto.UUID.t(), String.t()) :: :ok | {:error, term()}
  def release(viewer, session_id, holder), do: delete(viewer_key(viewer), session_id, holder)

  @doc "Ends the claim made by opening a session that no socket has taken over."
  @spec release_reservation(viewer(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def release_reservation(viewer, session_id),
    do: delete(viewer_key(viewer), session_id, @open_holder)

  @doc "Deletes claims that expired. They already stopped counting."
  @spec prune() :: :ok | {:error, term()}
  def prune do
    LiveClaim
    |> Ash.Query.filter(expires_at <= fragment("statement_timestamp()"))
    |> destroy()
  end

  # Serializes one user's admissions until the transaction ends. The time comes
  # from the database so every node judges expiry by the same clock.
  defp lock(key) do
    case Repo.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
           "camera_live_budget:" <> key
         ]) do
      {:ok, _} -> db_now()
      {:error, _} = error -> error
    end
  end

  defp db_now do
    case Repo.query("SELECT clock_timestamp()") do
      {:ok, %{rows: [[now]]}} -> {:ok, now}
      {:error, _} = error -> error
    end
  end

  defp admit(key, session_id, now) do
    with {:ok, limit} <- limit(),
         {:ok, held} <- held_sessions(key, now) do
      if session_id in held or length(held) < limit,
        do: :ok,
        else: {:error, :live_budget_exhausted}
    end
  end

  defp limit do
    case LiveBudgetSettings.get_settings(actor: actor()) do
      {:ok, nil} -> {:ok, LiveBudgetSettings.default_limit()}
      {:ok, settings} -> {:ok, settings.per_viewer_live_limit}
      {:error, _} = error -> error
    end
  end

  defp held_sessions(key, now) do
    LiveClaim
    |> Ash.Query.filter(
      viewer_id == ^key and expires_at > ^now and
        relay_session.status in ^@live_statuses and relay_session.lease_expires_at > ^now
    )
    |> Ash.Query.select([:relay_session_id])
    |> Ash.read(actor: actor())
    |> case do
      {:ok, claims} -> {:ok, claims |> Enum.map(& &1.relay_session_id) |> Enum.uniq()}
      {:error, _} = error -> error
    end
  end

  defp claim(key, session_id, holder, now, ttl_seconds) do
    LiveClaim
    |> Ash.Changeset.for_create(:claim, %{
      viewer_id: key,
      relay_session_id: session_id,
      holder: holder,
      expires_at: DateTime.shift(now, second: ttl_seconds)
    })
    |> Ash.create(actor: actor())
    |> case do
      {:ok, _claim} -> :ok
      {:error, _} = error -> error
    end
  end

  defp delete(key, session_id, holder) do
    LiveClaim
    |> Ash.Query.filter(
      viewer_id == ^key and relay_session_id == ^session_id and holder == ^holder
    )
    |> destroy()
  end

  defp destroy(query) do
    case Ash.bulk_destroy(query, :destroy, %{},
           actor: actor(),
           strategy: :atomic,
           return_errors?: true
         ) do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  # Matches RelaySession.requested_by. A requester without an identity shares
  # one budget with every other such requester rather than escaping the limit.
  defp viewer_key(%{user: %{} = user}), do: viewer_key(user)
  defp viewer_key(%{id: id}) when not is_nil(id), do: to_string(id)
  defp viewer_key(%{email: email}) when not is_nil(email), do: to_string(email)
  defp viewer_key(_viewer), do: "unidentified"

  defp actor, do: SystemActor.system(:camera_live_budget)
end

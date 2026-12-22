defmodule ServiceRadar.Inventory.ExposureSnapshotScopes do
  @moduledoc """
  Pending scopes for the single exposure snapshot publisher.

  Replaces the per-device `ExposureSnapshotWorker` Oban fan-out: demand paths
  write one row per scope here and ensure the singleton publisher job, which
  drains due rows oldest-first and exits when the table is empty. One row per
  scope (`scope_ord`, NULL for the fleet-wide scope), updated in place;
  completed rows persist as the publish ledger. Rows are never deleted by the
  publisher: failures back off and retry, and dead rows wait for the next
  demand signal.

  Fresh demand resets attempts: a re-pended scope is a new obligation even
  when an earlier one poisoned.
  """

  alias ServiceRadar.Inventory.ExposureSnapshotPublisherWorker
  alias ServiceRadar.Repo

  @table "platform.exposure_snapshot_scopes"
  @dead_attempts 10
  @lease_seconds 1_800
  @backoff_seconds 30
  @backoff_cap_seconds 3_600

  @doc "Records demand for a scope (nil for fleet-wide) and ensures the publisher."
  def request(scope) when is_nil(scope) or (is_integer(scope) and scope >= 1) do
    pend(scope)
    ensure_publisher()
  end

  @doc "Like `request/1`, but raises when the publisher job cannot be inserted."
  def request!(scope) when is_nil(scope) or (is_integer(scope) and scope >= 1) do
    pend(scope)
    Oban.insert!(ExposureSnapshotPublisherWorker.new(%{}))
    :ok
  end

  defp pend(scope) do
    # Fresh demand keeps the row id but clears the claim. If the session
    # loses its lock, another job can claim this row before the first exits.
    Repo.query!(
      """
      INSERT INTO #{@table} (scope_ord, status, attempts, not_before, error, updated_at)
      VALUES ($1, 'pending', 0, now(), NULL, now())
      ON CONFLICT (scope_ord) DO UPDATE
        SET status = 'pending', attempts = 0, not_before = now(), error = NULL,
            generation_id = NULL, claimed_by = NULL, lease_expires_at = NULL,
            updated_at = now()
      """,
      [scope]
    )
  end

  @doc "Ensures one publisher job; a no-op while one is pending or scheduled."
  def ensure_publisher do
    # Unique on [:worker] over available/scheduled: an executing job never
    # blocks the next ensure, so a crashed publisher resumes without waiting
    # out the stale-row reap. The session advisory lock serializes publishers;
    # a run that finds the lock held exits quietly because the running drain
    # already covers the table.
    case %{} |> ExposureSnapshotPublisherWorker.new() |> Oban.insert() do
      {:ok, _job} -> :ok
      {:error, _reason} -> :ok
    end
  end

  @doc "Claims the oldest due row for `job_id`, or `:none` when the table is quiet."
  def claim(job_id) do
    case Repo.query(
           """
           UPDATE #{@table}
           SET status = 'publishing', generation_id = NULL, claimed_by = $1,
               lease_expires_at = now() + make_interval(secs => $2), updated_at = now()
           WHERE id = (
             SELECT id FROM #{@table}
             WHERE status IN ('pending', 'preparing', 'failed') AND not_before <= now()
             ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED
           )
           RETURNING id, scope_ord
           """,
           [job_id, @lease_seconds]
         ) do
      {:ok, %{rows: [[id, scope]]}} -> {:ok, %{id: id, scope_ord: scope}}
      {:ok, %{rows: []}} -> :none
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Marks a scope complete when its claim still tracks the completed generation."
  def complete(id, generation_id) do
    Repo.query!(
      """
      UPDATE #{@table} SET status = 'complete', error = NULL, updated_at = now()
      WHERE id = $1 AND status = 'publishing' AND generation_id = $2
      """,
      [id, generation_id]
    )

    :ok
  end

  @doc """
  True when a complete generation covering the scope finished after the scope
  was last requested. A stale request fulfilled by a newer generation needs
  no new publication; the publisher completes such scopes without a
  generation. Nil (global) scopes always publish; aborted generations never
  fulfill.
  """
  def fulfilled_since_request?(id) do
    case Repo.query(
           """
           SELECT EXISTS (
             SELECT 1 FROM platform.exposure_snapshot_generations g
             JOIN #{@table} s ON s.id = $1
             WHERE g.status = 'complete'
               AND (g.control->>'scope' IS NULL OR (g.control->>'scope')::bigint = s.scope_ord)
               AND g.updated_at > s.not_before
               AND s.scope_ord IS NOT NULL
           )
           """,
           [id]
         ) do
      {:ok, %{rows: [[fulfilled]]}} -> fulfilled
      {:error, _reason} -> false
    end
  end

  @doc """
  Completes a claimed row whose scope was fulfilled by a newer generation.
  Requires the `publishing` claim like `complete/2`, so a concurrently
  re-pended row stays pending.
  """
  def complete_fulfilled(id) do
    Repo.query!(
      """
      UPDATE #{@table} SET status = 'complete', error = NULL, updated_at = now()
      WHERE id = $1 AND status = 'publishing'
      """,
      [id]
    )

    :ok
  end

  @doc """
  Terminates legacy-format `ExposureSnapshotWorker` queue rows with the same
  rule the queue clause applies at execution: an integer `device_ord` adopts
  that scope if absent, a missing `device_ord` adopts the fleet-wide scope,
  and the row completes; a row naming an invalid scope cancels. Rows already
  executing are left for their owner. Idempotent and safe to repeat: adoption
  never modifies an existing scope row, and only rows no production code
  enqueues anymore match.
  """
  def sweep_legacy_queue do
    {:ok, %{rows: rows}} =
      Repo.query(
        """
        SELECT id, args->>'device_ord' FROM platform.oban_jobs
        WHERE worker = 'ServiceRadar.Inventory.ExposureSnapshotWorker'
          AND state IN ('available', 'scheduled', 'retryable')
        ORDER BY id
        """,
        []
      )

    rows
    |> Enum.reduce(%{adopted: 0, terminated: 0}, fn [job_id, device_ord], acc ->
      case parse_scope(device_ord) do
        {:ok, scope} ->
          adopt_legacy(scope)
          terminate_legacy_job(job_id, "completed")
          %{acc | adopted: acc.adopted + 1, terminated: acc.terminated + 1}

        :error ->
          terminate_legacy_job(job_id, "cancelled")
          %{acc | terminated: acc.terminated + 1}
      end
    end)
    |> then(&{:ok, &1})
  end

  defp parse_scope(nil), do: {:ok, nil}

  defp parse_scope(value) when is_integer(value) and value >= 1, do: {:ok, value}

  defp parse_scope(value) when is_binary(value) do
    case Integer.parse(value) do
      {ordinal, ""} when ordinal >= 1 -> {:ok, ordinal}
      _ -> :error
    end
  end

  defp parse_scope(_value), do: :error

  defp terminate_legacy_job(job_id, state) do
    Repo.query!(
      """
      UPDATE platform.oban_jobs
      SET state = $2::oban_job_state,
          completed_at = CASE WHEN $2::oban_job_state = 'completed' THEN now() ELSE completed_at END,
          cancelled_at = CASE WHEN $2::oban_job_state = 'cancelled' THEN now() ELSE cancelled_at END
      WHERE id = $1 AND state IN ('available', 'scheduled', 'retryable')
      """,
      [job_id, state]
    )

    :ok
  end

  @doc """
  Adopts a legacy queue scope (nil for fleet-wide): inserts it `pending` when
  no row exists (never touching an existing row) and ensures the publisher.
  Queue-executed legacy jobs call this instead of publishing, so no old-format
  row survives an upgrade by snoozing.
  """
  def adopt_legacy(scope) when is_nil(scope) or (is_integer(scope) and scope >= 1) do
    Repo.query!(
      """
      INSERT INTO #{@table} (scope_ord, status, attempts, not_before, error, updated_at)
      VALUES ($1, 'pending', 0, now(), NULL, now())
      ON CONFLICT (scope_ord) DO NOTHING
      """,
      [scope]
    )

    ensure_publisher()
  end

  @doc """
  Delays a due fleet-wide row by the base backoff, pacing the fleet
  republish a gap abort requests.
  """
  def back_off_fleet do
    Repo.query!(
      """
      UPDATE #{@table}
      SET not_before = now() + make_interval(secs => $1), updated_at = now()
      WHERE scope_ord IS NULL AND status = 'pending' AND not_before <= now()
      """,
      [@backoff_seconds]
    )

    :ok
  end

  @doc "Parks a scope for preparation with backoff; the prepare completion re-ensures."
  def defer_preparing(id) do
    Repo.query!(
      """
      UPDATE #{@table}
      SET status = 'preparing', not_before = now() + make_interval(secs => $2),
          updated_at = now()
      WHERE id = $1 AND status = 'publishing'
      """,
      [id, @backoff_seconds]
    )

    :ok
  end

  @doc """
  Records a scope failure with backoff, or dead-letters past the cap. Returns
  `:ok` without counting an attempt when fresh demand already re-pended the row.
  """
  def fail(id, reason) do
    case Repo.query(
           """
           UPDATE #{@table}
           SET attempts = attempts + 1,
               status = CASE WHEN attempts + 1 >= $5 THEN 'dead' ELSE 'failed' END,
               not_before = now() + make_interval(secs => LEAST($2 * (attempts + 1), $3)),
               error = $4, updated_at = now()
           WHERE id = $1 AND status = 'publishing'
           RETURNING attempts
           """,
           [id, @backoff_seconds, @backoff_cap_seconds, encode_reason(reason), @dead_attempts]
         ) do
      {:ok, %{rows: []}} ->
        :ok

      {:ok, %{rows: [[attempts]]}} when attempts >= @dead_attempts ->
        :telemetry.execute(
          [:serviceradar, :exposure, :snapshot, :scope_dead],
          %{attempts: attempts},
          %{scope_id: id}
        )

        {:dead, attempts}

      {:ok, %{rows: [[attempts]]}} ->
        {:failed, attempts}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode_reason(reason) when is_exception(reason), do: Exception.message(reason)
  defp encode_reason(reason) when is_atom(reason) or is_binary(reason), do: to_string(reason)
  defp encode_reason(reason), do: inspect(reason)

  @doc "Publishing rows whose lease expired, oldest first, for orphan adoption."
  def expired_publishing do
    Repo.query!(
      """
      SELECT id, scope_ord, generation_id FROM #{@table}
      WHERE status = 'publishing' AND lease_expires_at < now()
      ORDER BY id FOR UPDATE SKIP LOCKED
      """,
      []
    ).rows
  end

  @doc """
  Releases a claim without re-pending: the row stays `publishing` with an
  expired lease, so the next pass adopts it — completing without republish
  when its generation finished, republishing only when it did not.
  """
  def release(id) do
    Repo.query!(
      """
      UPDATE #{@table}
      SET claimed_by = NULL, lease_expires_at = now() - make_interval(secs => 1), updated_at = now()
      WHERE id = $1 AND status = 'publishing'
      """,
      [id]
    )

    :ok
  end

  @doc "Re-pends an adopted scope after its orphaned generation was aborted."
  def requeue(id) do
    Repo.query!(
      """
      UPDATE #{@table}
      SET status = 'pending', generation_id = NULL, claimed_by = NULL,
          lease_expires_at = NULL, not_before = now(), updated_at = now()
      WHERE id = $1 AND status = 'publishing'
      """,
      [id]
    )

    :ok
  end

  @doc """
  If the job still owns the scope, returns it to pending with attempts unchanged.
  The scope was already due. Advancing `not_before` would hide a covering
  generation completed since the last `fulfilled_since_request?/1` check.
  """
  def requeue(id, job_id) do
    Repo.query!(
      """
      UPDATE #{@table}
      SET status = 'pending', generation_id = NULL, claimed_by = NULL,
          lease_expires_at = NULL, updated_at = now()
      WHERE id = $1 AND status = 'publishing' AND claimed_by = $2
      """,
      [id, job_id]
    )

    :ok
  end

  @doc "Records which generation is publishing a claimed scope."
  def track_generation(id, generation_id) do
    Repo.query!(
      """
      UPDATE #{@table} SET generation_id = $2, updated_at = now()
      WHERE id = $1 AND status = 'publishing'
      """,
      [id, generation_id]
    )

    :ok
  end

  @doc "Whether any scope row still needs a publisher pass."
  def pending? do
    Repo.query!(
      "SELECT 1 FROM #{@table} WHERE status IN ('pending', 'publishing', 'preparing', 'failed') LIMIT 1",
      []
    ).rows != []
  end
end

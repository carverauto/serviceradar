defmodule ServiceRadar.SweepJobs.LeasePassWorker do
  @moduledoc """
  Runs `ServiceRadar.SweepJobs.LeasePass` from the Oban crontab every five minutes, which keeps
  a connected agent's lease horizon full and applies group, agent and setting changes.

  The pass is idempotent, so a skipped or failed run is caught up by the next one.

  A run holds the pass advisory lock on a dedicated direct session
  (`ServiceRadar.Repo.DirectSession`, outside the pool, owned by the job process) for the
  whole pass and releases it in an `ensure` block. Death of the process or node closes the
  socket and PostgreSQL releases the lock. A run that starts while another holds the lock
  skips its tick: the holder covers it, and two passes never grind against each other.

  The run is killed after `timeout/1` (Oban `TimeoutError`, a failed attempt like any
  other): with `max_attempts: 1` the row ends terminal, never `executing`, so the timeout
  leaves no orphan behind and the next tick enqueues normally.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled]]

  alias ServiceRadar.Repo.DirectSession
  alias ServiceRadar.SweepJobs.LeasePass
  alias ServiceRadar.SweepJobs.RecoveryRetryIntents

  require Logger

  # Stable lock key. Session scope (not `pg_advisory_xact_lock`): the pass spans many
  # transactions on pooled connections, while the lock lives on the dedicated session.
  @advisory_lock_key "sweep_lease_pass"
  @take_lock_sql "SELECT pg_try_advisory_lock(hashtextextended($1, 0))"
  @unlock_lock_sql "SELECT pg_advisory_unlock(hashtextextended($1, 0))"

  @lock_timeout_ms 10_000

  # Provisional backstop (task 1.9 measures the post-fix pass and tightens it): well
  # above the slowest measured full re-issue (169 s pre-fix) and a whole pass over all
  # agents.
  @timeout_ms 15 * 60_000

  @doc "Provisional execution backstop in milliseconds (see task 1.9)."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @impl Oban.Worker
  def timeout(_job), do: @timeout_ms

  @impl Oban.Worker
  def perform(_job) do
    case with_pass_lock(&run_pass/0) do
      {:error, {:direct_session_unavailable, reason}} ->
        {:error, {:lease_pass_lock_session_unavailable, reason}}

      result ->
        result
    end
  end

  defp run_pass do
    started_at = DateTime.utc_now()

    case LeasePass.run(started_at) do
      {:ok, summary} ->
        if summary.scheduled + summary.dropped + summary.revoked + summary.pushed +
             summary.withdrawn + summary.missed_offline + summary.missed_exhausted +
             summary.errors > 0 do
          Logger.info("Sweep lease pass: #{inspect(summary)}")
        end

        if summary.errors == 0 do
          case RecoveryRetryIntents.reconciled_before(started_at) do
            {:ok, _count} -> :ok
            {:error, _} = error -> error
          end
        else
          :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The pass lock lives on a dedicated direct session, never on a pooled connection
  # (through a transaction-mode pooler an unlock could land on another backend and
  # miss). A second run that finds the lock held skips its tick: the holder covers it.
  defp with_pass_lock(fun) do
    DirectSession.run(fn session ->
      case Postgrex.query(session, @take_lock_sql, [@advisory_lock_key],
             timeout: @lock_timeout_ms
           ) do
        {:ok, %{rows: [[true]]}} ->
          try do
            fun.()
          after
            release_pass_lock(session)
          end

        {:ok, %{rows: [[false]]}} ->
          Logger.info("Sweep lease pass: another run holds the pass lock, skipping this tick")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  # Best effort: the session closes when `DirectSession.run/1` returns (releasing the
  # lock either way), and on a timeout kill the socket may already be gone.
  defp release_pass_lock(session) do
    try do
      Postgrex.query(session, @unlock_lock_sql, [@advisory_lock_key], timeout: @lock_timeout_ms)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end
end

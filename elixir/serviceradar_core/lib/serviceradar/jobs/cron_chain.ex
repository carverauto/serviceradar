defmodule ServiceRadar.Jobs.CronChain do
  @moduledoc """
  Runs workers by a cron expression in an application whose Oban never inserts cron
  jobs.

  `Oban.Plugins.Cron` works only on the Oban leader. web-ng never leads, so that
  core stays the scheduler, and a crontab in its configuration does nothing without
  any sign of it. A worker of such an application schedules itself instead: a
  `ServiceRadar.ObanEnsureScheduled` process calls `ensure_scheduled/2` every
  minute, and each run inserts the next one through `run/3`.

  At most one run of a worker is pending, however many servers there are, because
  both inserts are unique. Ticks that pass while a run is late are not made up for.

  The jobs carry their cron expression like those of `Oban.Plugins.Cron`, and the
  schedule is given to `ServiceRadar.Jobs.JobHealthMonitor`. A worker that stops
  completing, or never did, is reported as overdue from its cron expression.

  A job without the expression, such as a manual run, is not part of the chain and
  never continues it.
  """

  import Ecto.Query, only: [from: 2]

  alias Oban.Cron.Expression
  alias Oban.Job
  alias ServiceRadar.Jobs.JobHealthMonitor
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport

  require Logger

  @timezone "Etc/UTC"
  @incomplete ["suspended", "available", "scheduled", "executing", "retryable"]

  @doc """
  Returns `expression`, or raises for one that has no recurring schedule.

  `setting` names the setting it comes from. Release configuration calls this, so
  that a typing mistake stops the start instead of the job.
  """
  @spec validate!(String.t(), String.t()) :: String.t()
  def validate!(setting, expression) do
    case parse(expression) do
      {:ok, _cron} ->
        expression

      {:error, {:invalid_cron, _expression, reason}} ->
        raise ArgumentError,
              "#{setting}=#{inspect(expression)} is not a usable cron expression: #{reason}"
    end
  end

  @doc "The cron expression a job was scheduled with, or `nil` if it is not part of a chain."
  @spec expression(Job.t()) :: String.t() | nil
  def expression(%Job{meta: %{"cron_expr" => expression}}), do: expression
  def expression(%Job{}), do: nil

  @doc """
  Inserts the next run of `worker`, unless a run is pending or executing.

  A pending run that was scheduled with another expression is moved, so a changed
  setting takes effect at once. `nil` is the expression of a disabled job: nothing
  is inserted, and a run that is still pending ends the chain.
  """
  @spec ensure_scheduled(module(), String.t() | nil) ::
          {:ok, Job.t() | :already_scheduled | :disabled} | {:error, term()}
  def ensure_scheduled(_worker, nil), do: {:ok, :disabled}

  def ensure_scheduled(worker, expression) do
    case parse(expression) do
      {:ok, cron} ->
        JobHealthMonitor.expect(%{Oban.Worker.to_string(worker) => {expression, @timezone}})
        next = Expression.next_at(cron, DateTime.utc_now())

        cond do
          not ObanSupport.available?() -> {:error, :oban_unavailable}
          job = incomplete(worker) -> follow(job, expression, next)
          true -> insert(worker, expression, next, :incomplete)
        end

      {:error, reason} = error ->
        Logger.error("#{inspect(worker)} is not scheduled: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Runs `fun` as the work of `job` and returns its result.

  Inserts the next run when `job` is part of the chain and will not run again.
  """
  @spec run(Job.t(), String.t() | nil, (-> Oban.Worker.result())) :: Oban.Worker.result()
  def run(%Job{} = job, expression, fun) do
    result = fun.()

    if expression && expression(job) && finished?(job, result) do
      with {:error, reason} <- insert_next(job, expression) do
        Logger.warning("Failed to schedule the next run of #{job.worker}: #{inspect(reason)}")
      end
    end

    result
  end

  defp finished?(%Job{attempt: attempt, max_attempts: max_attempts}, {:error, _reason}),
    do: attempt >= max_attempts

  defp finished?(_job, {:snooze, _period}), do: false
  defp finished?(_job, _result), do: true

  # Counted from the later time, so that a server whose clock is behind the one that
  # staged this job does not schedule the same tick again.
  defp insert_next(job, expression) do
    with {:ok, cron} <- parse(expression),
         {:ok, worker} <- Oban.Worker.from_string(job.worker) do
      after_time = Enum.max([DateTime.utc_now(), job.scheduled_at], DateTime)
      # This job is still executing, so only a scheduled one is a duplicate.
      insert(worker, expression, Expression.next_at(cron, after_time), :scheduled)
    end
  end

  defp insert(worker, expression, at, duplicate_states) do
    ObanSupport.safe_insert(
      worker.new(%{},
        scheduled_at: at,
        meta: meta(expression),
        unique: [period: :infinity, states: duplicate_states]
      )
    )
  end

  defp incomplete(worker) do
    Repo.one(
      from(j in Job,
        where: j.worker == ^Oban.Worker.to_string(worker) and j.state in ^@incomplete,
        where: fragment("jsonb_exists(?, 'cron_expr')", j.meta),
        order_by: j.id,
        limit: 1
      ),
      prefix: ObanSupport.prefix()
    )
  end

  defp follow(%Job{state: "scheduled"} = job, expression, next) do
    if expression(job) != expression do
      Repo.update_all(
        from(j in Job, where: j.id == ^job.id and j.state == "scheduled"),
        [set: [scheduled_at: next, meta: Map.merge(job.meta, meta(expression))]],
        prefix: ObanSupport.prefix()
      )
    end

    {:ok, :already_scheduled}
  end

  defp follow(_job, _expression, _next), do: {:ok, :already_scheduled}

  defp meta(expression), do: %{"cron_expr" => expression, "cron_tz" => @timezone}

  defp parse(expression) do
    case Expression.parse(expression) do
      {:ok, %Expression{reboot?: true}} ->
        {:error, {:invalid_cron, expression, "it does not recur"}}

      {:ok, cron} ->
        {:ok, cron}

      {:error, error} ->
        {:error, {:invalid_cron, expression, Exception.message(error)}}
    end
  end
end

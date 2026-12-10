defmodule ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker do
  @moduledoc """
  Operator-triggered Oban worker that runs
  `ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration` in the background
  on the `:maintenance` queue.

  Uniqueness over `:incomplete` ensures at most one online trace table
  migration job is queued or running across the cluster, while the migration
  engine itself holds a PostgreSQL advisory lock.

  ## Enqueueing

      ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker.enqueue()
      ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker.enqueue(%{
        "throttle_ms" => 500,
        "pause_bound_ms" => 15_000
      })
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration
  alias ServiceRadar.SweepJobs.ObanSupport

  require Logger

  @allowed_int_opts %{
    "throttle_ms" => {:throttle_ms, 0},
    "catch_up_threshold" => {:catch_up_threshold, 0},
    "max_catch_up_passes" => {:max_catch_up_passes, 0},
    "pause_bound_ms" => {:pause_bound_ms, 1},
    "drain_timeout_ms" => {:drain_timeout_ms, 0},
    "retention_days" => {:retention_days, 1}
  }

  @doc """
  Enqueues an online StarRocks trace table migration job.

  Optional `args` map accepts integer tuning overrides: `"throttle_ms"`,
  `"catch_up_threshold"`, `"max_catch_up_passes"`, `"pause_bound_ms"`,
  `"drain_timeout_ms"`, and `"retention_days"`.
  """
  @spec enqueue(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(args \\ %{}) when is_map(args) do
    args
    |> new()
    |> ObanSupport.safe_insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if Destination.enabled?() do
      opts = parse_opts(args)

      case TraceTableOnlineMigration.run(opts) do
        {:ok, :already_partitioned} ->
          Logger.info("StarRocks trace tables are already on the partitioned layout")
          :ok

        {:ok, :migrated} ->
          Logger.info("StarRocks trace tables online migration completed")
          :ok

        {:error, :migration_in_progress} ->
          {:snooze, 60}

        {:error, reason} ->
          Logger.warning("StarRocks trace tables online migration failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      Logger.info("StarRocks is disabled; skipping trace tables online migration")
      :ok
    end
  end

  @doc false
  @spec parse_opts(map() | nil) :: keyword()
  def parse_opts(args) when is_map(args) do
    Enum.reduce(@allowed_int_opts, [], fn {string_key, {opt_key, min_val}}, acc ->
      case Map.get(args, string_key) do
        value when is_integer(value) and value >= min_val -> [{opt_key, value} | acc]
        _ -> acc
      end
    end)
  end

  def parse_opts(_args), do: []
end

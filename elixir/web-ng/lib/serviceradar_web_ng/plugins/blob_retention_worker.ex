defmodule ServiceRadarWebNG.Plugins.BlobRetentionWorker do
  @moduledoc """
  Oban worker for plugin package blob retention.

  Runs by `OBJECT_STORE_RETENTION_CRON` when `OBJECT_STORE_RETENTION_ENABLED=true`.
  See `ServiceRadar.Jobs.CronChain`.
  """

  use Oban.Worker,
    queue: :web_maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Jobs.CronChain
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadarWebNG.Plugins.BlobRetention

  require Logger

  @doc "The cron expression this job runs by, or `nil` while it is disabled."
  @spec schedule() :: String.t() | nil
  def schedule, do: if(config(:enabled?, false), do: config(:cron, "0 3 * * *"))

  @doc "Inserts the next scheduled run unless one is pending. Does nothing while disabled."
  @spec ensure_scheduled() ::
          {:ok, Oban.Job.t() | :already_scheduled | :disabled} | {:error, term()}
  def ensure_scheduled, do: CronChain.ensure_scheduled(__MODULE__, schedule())

  @doc """
  Enqueue a manual plugin blob retention run.
  """
  @spec enqueue_manual(keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_manual(opts \\ []) do
    if ObanSupport.available?() do
      opts
      |> manual_args()
      |> new()
      |> ObanSupport.safe_insert()
    else
      {:error, :oban_unavailable}
    end
  end

  # One object-store request after the other.
  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    CronChain.run(job, schedule(), fn -> run(args) end)
  end

  defp run(args) do
    if enabled?(args) do
      case BlobRetention.run(
             dry_run?: bool_arg(args, "dry_run", config(:dry_run?, true)),
             plugin_orphan_grace_seconds:
               int_arg(args, "plugin_orphan_grace_seconds", config(:plugin_orphan_grace_seconds, 604_800))
           ) do
        {:ok, _summary} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      Logger.debug("PluginBlobRetentionWorker skipped because object store retention is disabled")
      :ok
    end
  end

  defp enabled?(args), do: bool_arg(args, "enabled", config(:enabled?, false))

  defp manual_args(opts) do
    %{"enabled" => true, "manual" => true}
    |> maybe_put("dry_run", Keyword.get(opts, :dry_run?))
    |> maybe_put("plugin_orphan_grace_seconds", Keyword.get(opts, :plugin_orphan_grace_seconds))
  end

  defp config(key, default) do
    :serviceradar_web_ng
    |> Application.get_env(:object_store_retention, [])
    |> Keyword.get(key, default)
  end

  defp bool_arg(args, key, default) do
    case Map.get(args, key) do
      value when value in [true, "true", "1", 1, "yes"] -> true
      value when value in [false, "false", "0", 0, "no"] -> false
      _ -> default
    end
  end

  defp int_arg(args, key, default) do
    case Map.get(args, key) do
      value when is_integer(value) -> value
      value when is_binary(value) -> parse_int(value, default)
      _ -> default
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_int(value, default) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> default
    end
  end
end

defmodule ServiceRadarWebNG.Devices.BulkDeviceImportWorker do
  @moduledoc """
  Oban background worker for high-scale (8,000+ row) CSV device and camera
  imports.

  Runs on `:web_maintenance` (a web-ng-only queue so core-elx never attempts to
  load `ServiceRadarWebNG` worker modules), processes devices in bounded
  250-500 row chunks via `ServiceRadarWebNG.Devices.BulkDeviceImporter`,
  broadcasts live chunk progress and completion over `ServiceRadar.PubSub`, and
  enqueues a single coalesced `PluginCredentialRuleReconcileWorker` run once the
  final chunk commits.
  """

  use Oban.Worker,
    queue: :web_maintenance,
    max_attempts: 3

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadarWebNG.Devices.BulkDeviceImporter

  require Logger

  @doc "PubSub topic for progress and completion updates of a bulk import job."
  @spec progress_topic(String.t()) :: String.t()
  def progress_topic(import_id) when is_binary(import_id), do: "devices:bulk_import:#{import_id}"

  @doc "Subscribes the caller to live progress updates for `import_id`."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(import_id) when is_binary(import_id) do
    Phoenix.PubSub.subscribe(ServiceRadar.PubSub, progress_topic(import_id))
  end

  @doc "Unsubscribes the caller from progress updates for `import_id`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(import_id) when is_binary(import_id) do
    Phoenix.PubSub.unsubscribe(ServiceRadar.PubSub, progress_topic(import_id))
  end

  @doc """
  Enqueues a chunked background bulk device import job.

  All Oban job args are serialized with string keys and plain JSON primitives
  (no structs). Returns `{:ok, import_id, job}` on success or
  `{:error, :oban_unavailable}` when Oban is not running.
  """
  @spec enqueue([map()], keyword()) :: {:ok, String.t(), Oban.Job.t()} | {:error, term()}
  def enqueue(devices, opts \\ []) when is_list(devices) do
    if ObanSupport.available?() do
      import_id = Keyword.get(opts, :import_id) || Ecto.UUID.generate()
      args = build_job_args(import_id, devices, opts)

      case args |> new() |> ObanSupport.safe_insert() do
        {:ok, %Oban.Job{} = job} -> {:ok, import_id, job}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :oban_unavailable}
    end
  end

  @doc false
  @spec build_job_args(String.t(), [map()], keyword()) :: map()
  def build_job_args(import_id, devices, opts \\ []) when is_binary(import_id) and is_list(devices) do
    %{
      "import_id" => import_id,
      "devices" => Enum.map(devices, &serialize_device_arg/1),
      "default_partition" => Keyword.get(opts, :default_partition, "default"),
      "chunk_size" => Keyword.get(opts, :chunk_size, BulkDeviceImporter.default_chunk_size()),
      "dry_run" => Keyword.get(opts, :dry_run, false) == true,
      "reconcile" => Keyword.get(opts, :reconcile, true) == true,
      "requested_by" => Keyword.get(opts, :requested_by)
    }
  end

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 30)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) when is_map(args) do
    perform_args(args, [])
  end

  @doc false
  @spec perform_args(map(), keyword()) :: :ok | {:error, term()}
  def perform_args(args, opts \\ []) when is_map(args) do
    import_id = Map.get(args, "import_id") || Ecto.UUID.generate()
    devices = Map.get(args, "devices") || []
    default_partition = Map.get(args, "default_partition") || "default"
    chunk_size = Map.get(args, "chunk_size") || BulkDeviceImporter.default_chunk_size()
    dry_run? = Map.get(args, "dry_run") == true
    reconcile? = Map.get(args, "reconcile", true) == true
    broadcast_fn = Keyword.get(opts, :broadcast_fn, &default_broadcast/2)
    scope = Keyword.get(opts, :scope, %{actor: SystemActor.system(:bulk_device_import)})

    importer_opts =
      opts
      |> Keyword.take([:upsert_fn, :resolve_hostname_fn, :reconcile_fn, :max_reported_errors, :dns_timeout])
      |> Keyword.merge(
        default_partition: default_partition,
        chunk_size: chunk_size,
        dry_run: dry_run?,
        reconcile: reconcile?,
        on_progress: fn progress ->
          broadcast_fn.(import_id, {:bulk_device_import_progress, import_id, progress})
        end
      )

    {:ok, summary} = BulkDeviceImporter.import_chunks(scope, devices, importer_opts)

    Logger.info(
      "Bulk device import finished import_id=#{import_id} total=#{summary.total} " <>
        "created=#{summary.created} updated=#{summary.updated} failed=#{summary.failed} " <>
        "chunks=#{summary.chunks} dry_run=#{summary.dry_run} reconcile_enqueued=#{summary.reconcile_enqueued}"
    )

    broadcast_fn.(
      import_id,
      {:bulk_device_import_completed, import_id, Map.put(summary, :import_id, import_id)}
    )

    :ok
  rescue
    exception ->
      import_id = Map.get(args, "import_id") || "unknown"
      message = Exception.message(exception)
      broadcast_fn = Keyword.get(opts, :broadcast_fn, &default_broadcast/2)

      Logger.error("Bulk device import crashed import_id=#{import_id}: #{message}")
      broadcast_fn.(import_id, {:bulk_device_import_failed, import_id, %{import_id: import_id, error: message}})
      {:error, message}
  end

  defp default_broadcast(import_id, message) do
    if Process.whereis(ServiceRadar.PubSub) do
      Phoenix.PubSub.broadcast(ServiceRadar.PubSub, progress_topic(import_id), message)
    end

    :ok
  end

  defp serialize_device_arg(device) when is_map(device) do
    %{
      "name" => string_field(device, :name),
      "hostname" => string_field(device, :hostname),
      "ip" => string_field(device, :ip),
      "mac" => string_field(device, :mac),
      "vendor_name" => string_field(device, :vendor_name),
      "model" => string_field(device, :model),
      "zone" => string_field(device, :zone),
      "partition" => string_field(device, :partition),
      "type" => string_field(device, :type),
      "tags" => serialize_tags(Map.get(device, :tags) || Map.get(device, "tags")),
      "metadata" => serialize_metadata(Map.get(device, :metadata) || Map.get(device, "metadata")),
      "source_line" => Map.get(device, :source_line) || Map.get(device, "source_line")
    }
    |> Enum.reject(fn
      {_k, nil} -> true
      {_k, ""} -> true
      {"tags", []} -> true
      {"metadata", m} when m == %{} -> true
      _ -> false
    end)
    |> Map.new()
  end

  defp string_field(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp serialize_tags(tags) when is_list(tags), do: Enum.filter(tags, &is_binary/1)

  defp serialize_tags(tags) when is_map(tags) do
    Enum.map(tags, fn
      {k, nil} -> to_string(k)
      {k, v} -> "#{k}=#{v}"
    end)
  end

  defp serialize_tags(_tags), do: []

  defp serialize_metadata(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} -> {to_string(k), v} end)
  end

  defp serialize_metadata(_metadata), do: %{}
end

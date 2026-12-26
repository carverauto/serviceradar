defmodule ServiceRadar.TelemetryWriter.SnapshotSyncWorker do
  @moduledoc """
  Periodically builds and publishes all nine D8 versioned snapshots consumed by
  `rust/snapshot-client` via `ServiceRadar.TelemetryWriter.SnapshotPublisher`.

  Hydrates each snapshot's `{version, sha256, kv_revision}` from the
  authoritative NATS KV manifest before publishing and commits manifest updates
  with `Nats-Expected-Last-Subject-Sequence` CAS so restarts and concurrent Core
  replicas never regress or collide on snapshot versions. Loader failures for a
  single family are logged and skipped while retaining the last valid payload.
  """

  use GenServer

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker.Loaders
  alias ServiceRadar.TelemetryWriter.StarRocksTuning

  require Logger

  @default_interval_ms to_timeout(second: 30)
  @default_initial_delay_ms 1_500
  @max_cas_attempts 3

  defstruct [
    :connect_fun,
    :interval_ms,
    :publish_opts,
    :loader_fun,
    :ensure_buckets_fun,
    :fetch_manifest_fun,
    :starrocks_tuning_fun,
    buckets_ready: false,
    versions: %{},
    digests: %{},
    revisions: %{},
    last_bucket_counts: nil
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Runs one snapshot sync cycle synchronously."
  @spec sync(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def sync(server \\ __MODULE__), do: GenServer.call(server, :sync, 30_000)

  @doc """
  Builds all 9 canonical D8 snapshot payloads from CNPG.

  Returns `{:ok, %{name => binary}}` when every loader succeeds, or
  `{:error, reason}` when the repo is unavailable or any loader fails.
  """
  @spec load_all_snapshots(keyword()) :: {:ok, %{String.t() => binary()}} | {:error, term()}
  def load_all_snapshots(opts \\ []) do
    with {:ok, %{results: results}} <- Loaders.load_all(opts) do
      errors = for {name, {:error, reason}} <- results, do: {name, reason}

      if errors == [] do
        {:ok, Map.new(results, fn {name, {:ok, payload}} -> {name, payload} end)}
      else
        {:error, {:snapshot_load_failed, Enum.sort(errors)}}
      end
    end
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    initial_delay_ms = Keyword.get(opts, :initial_delay_ms, @default_initial_delay_ms)
    sync_on_boot = Keyword.get(opts, :sync_on_boot, true)
    connect_fun = Keyword.get(opts, :connect_fun, &Connection.get/0)
    publish_opts = Keyword.get(opts, :publish_opts, [])

    state = %__MODULE__{
      connect_fun: connect_fun,
      interval_ms: interval_ms,
      publish_opts: publish_opts,
      loader_fun: Keyword.get(opts, :loader_fun, &Loaders.load_all/0),
      ensure_buckets_fun:
        Keyword.get(opts, :ensure_buckets_fun, fn ->
          SnapshotPublisher.ensure_buckets(connect_fun: connect_fun)
        end),
      fetch_manifest_fun:
        Keyword.get(opts, :fetch_manifest_fun, fn name ->
          SnapshotPublisher.fetch_manifest(name, publish_opts)
        end),
      starrocks_tuning_fun:
        Keyword.get(opts, :starrocks_tuning_fun, &StarRocksTuning.reconcile_settings/1)
    }

    if sync_on_boot and initial_delay_ms >= 0 do
      Process.send_after(self(), :sync, initial_delay_ms)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:sync, _from, state) do
    {result, next_state} = run_sync(state)
    {:reply, result, next_state}
  end

  @impl true
  def handle_info(:sync, state) do
    {_result, next_state} = run_sync(state)

    if state.interval_ms > 0 do
      Process.send_after(self(), :sync, state.interval_ms)
    end

    {:noreply, next_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp run_sync(state) do
    with {:ok, state} <- ensure_buckets(state),
         {:ok, results, settings} <- invoke_loader(state.loader_fun) do
      acc0 = %{
        versions: state.versions,
        digests: state.digests,
        revisions: state.revisions,
        published: [],
        errors: []
      }

      acc =
        Enum.reduce(SnapshotPublisher.snapshot_names(), acc0, fn name, acc ->
          sync_one(state, name, Map.get(results, name), acc)
        end)

      settings_published? = "settings" in acc.published
      next_bucket_counts = reconcile_starrocks(state, settings, settings_published?)

      next = %{
        state
        | versions: acc.versions,
          digests: acc.digests,
          revisions: acc.revisions,
          last_bucket_counts: next_bucket_counts
      }

      if acc.errors == [] do
        {{:ok, %{published: Enum.reverse(acc.published), versions: acc.versions}}, next}
      else
        Logger.warning("SnapshotSyncWorker partial failure",
          errors: inspect(Enum.reverse(acc.errors))
        )

        {{:error, {:partial_snapshot_publish, Enum.reverse(acc.errors)}}, next}
      end
    else
      {:error, reason} = err ->
        Logger.debug("SnapshotSyncWorker cycle deferred", reason: inspect(reason))
        {err, state}
    end
  end

  defp invoke_loader(loader_fun) do
    case loader_fun.() do
      {:ok, %{results: results} = bundle} when is_map(results) ->
        {:ok, results, Map.get(bundle, :settings)}

      {:ok, payloads} when is_map(payloads) ->
        results =
          Map.new(payloads, fn
            {name, {:ok, bin}} when is_binary(bin) -> {name, {:ok, bin}}
            {name, {:error, reason}} -> {name, {:error, reason}}
            {name, bin} when is_binary(bin) -> {name, {:ok, bin}}
          end)

        {:ok, results, nil}

      {:error, _} = err ->
        err
    end
  end

  defp sync_one(_state, _name, nil, acc), do: acc

  defp sync_one(_state, name, {:error, reason}, acc) do
    Logger.warning("SnapshotSyncWorker retaining previous snapshot after loader error",
      snapshot: name,
      reason: inspect(reason)
    )

    %{acc | errors: [{name, {:load_failed, reason}} | acc.errors]}
  end

  defp sync_one(state, name, {:ok, payload}, acc) when is_binary(payload) do
    digest = SnapshotPublisher.sha256_hex(payload)

    if Map.has_key?(acc.revisions, name) and Map.get(acc.digests, name) == digest do
      acc
    else
      publish_reconciled(state, name, payload, digest, acc, @max_cas_attempts)
    end
  end

  defp sync_one(state, name, payload, acc) when is_binary(payload) do
    sync_one(state, name, {:ok, payload}, acc)
  end

  defp publish_reconciled(_state, name, _payload, _digest, acc, 0) do
    %{acc | errors: [{name, :cas_conflict_exhausted} | acc.errors]}
  end

  defp publish_reconciled(state, name, payload, digest, acc, attempts_left) do
    case state.fetch_manifest_fun.(name) do
      {:error, reason} ->
        Logger.warning("SnapshotSyncWorker failed to read authoritative manifest",
          snapshot: name,
          reason: inspect(reason)
        )

        %{acc | errors: [{name, {:manifest_fetch_failed, reason}} | acc.errors]}

      {:ok, existing} ->
        handle_manifest_state(state, name, payload, digest, existing, acc, attempts_left)
    end
  end

  defp handle_manifest_state(_state, name, _payload, digest, %{sha256: digest} = existing, acc, _) do
    %{
      acc
      | versions: Map.put(acc.versions, name, existing.version),
        digests: Map.put(acc.digests, name, digest),
        revisions: Map.put(acc.revisions, name, existing.revision)
    }
  end

  defp handle_manifest_state(state, name, payload, digest, existing, acc, attempts_left) do
    {base_version, expected_rev} =
      case existing do
        %{version: v, revision: rev} -> {v, rev}
        nil -> {0, 0}
      end

    next_version = max(base_version, Map.get(acc.versions, name, 0)) + 1
    opts = Keyword.put(state.publish_opts, :expected_revision, expected_rev)

    case SnapshotPublisher.publish_with_revision(name, next_version, payload, opts) do
      {:ok, _manifest, new_rev} ->
        %{
          acc
          | versions: Map.put(acc.versions, name, next_version),
            digests: Map.put(acc.digests, name, digest),
            revisions: Map.put(acc.revisions, name, new_rev || expected_rev + 1),
            published: [name | acc.published]
        }

      {:error, {:cas_conflict, _}} ->
        Logger.info("SnapshotSyncWorker manifest CAS conflict; reloading and retrying",
          snapshot: name,
          expected_revision: expected_rev,
          attempts_left: attempts_left - 1
        )

        publish_reconciled(state, name, payload, digest, acc, attempts_left - 1)

      {:error, reason} ->
        %{acc | errors: [{name, reason} | acc.errors]}
    end
  end

  defp reconcile_starrocks(state, %Settings{} = settings, settings_published?) do
    bucket_counts = settings.bucket_counts || %{}

    if settings_published? or bucket_counts != state.last_bucket_counts do
      case state.starrocks_tuning_fun.(settings) do
        {:ok, _} ->
          bucket_counts

        {:error, reason} ->
          Logger.warning("SnapshotSyncWorker StarRocks tuning reconciliation failed",
            reason: inspect(reason)
          )

          state.last_bucket_counts
      end
    else
      state.last_bucket_counts
    end
  rescue
    error ->
      Logger.warning("SnapshotSyncWorker StarRocks tuning reconciliation raised",
        reason: Exception.message(error)
      )

      state.last_bucket_counts
  end

  defp reconcile_starrocks(state, _settings, _settings_published?), do: state.last_bucket_counts

  defp ensure_buckets(%{buckets_ready: true} = state), do: {:ok, state}

  defp ensure_buckets(state) do
    case state.ensure_buckets_fun.() do
      :ok -> {:ok, %{state | buckets_ready: true}}
      {:error, _} = err -> err
    end
  end
end

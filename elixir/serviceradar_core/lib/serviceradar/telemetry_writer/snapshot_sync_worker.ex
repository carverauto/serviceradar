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
    versions: %{},
    last_bucket_counts: nil,
    enrichment_cache: %{}
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Runs one snapshot sync cycle synchronously."
  @spec sync(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def sync(server \\ __MODULE__), do: GenServer.call(server, :sync, 30_000)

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
      loader_fun: Keyword.get(opts, :loader_fun, &load_for_sync/1),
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

  defp load_for_sync(enrichment_cache) do
    case ServiceRadar.TelemetryWriter.DbRoleGrants.ensure() do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Writer database grants deferred", reason: inspect(reason))
    end

    Loaders.load_all(enrichment_cache: enrichment_cache)
  end

  defp run_sync(state) do
    with {:ok, state} <- ensure_buckets(state),
         manifests =
           Map.new(SnapshotPublisher.snapshot_names(), &{&1, state.fetch_manifest_fun.(&1)}),
         {:ok, results, settings, enrichment_cache} <-
           invoke_loader(state.loader_fun, state.enrichment_cache) do
      acc0 = %{
        settings: settings,
        manifests: manifests,
        versions: state.versions,
        enrichment_cache: enrichment_cache,
        published: [],
        errors: []
      }

      acc =
        Enum.reduce(SnapshotPublisher.snapshot_names(), acc0, fn name, acc ->
          sync_one(state, name, Map.get(results, name), acc)
        end)

      settings_published? = "settings" in acc.published
      next_bucket_counts = reconcile_starrocks(state, acc.settings, settings_published?)

      next = %{
        state
        | versions: acc.versions,
          last_bucket_counts: next_bucket_counts,
          enrichment_cache: acc.enrichment_cache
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

  defp invoke_loader(loader_fun, enrichment_cache) do
    raw =
      if is_function(loader_fun, 1) do
        loader_fun.(enrichment_cache)
      else
        loader_fun.()
      end

    case raw do
      {:ok, %{results: results} = bundle} when is_map(results) ->
        next_cache = Map.get(bundle, :enrichment_cache, enrichment_cache)
        {:ok, results, Map.get(bundle, :settings), next_cache}

      {:ok, payloads} when is_map(payloads) ->
        results =
          Map.new(payloads, fn
            {name, {:ok, bin}} when is_binary(bin) -> {name, {:ok, bin}}
            {name, {:error, reason}} -> {name, {:error, reason}}
            {name, bin} when is_binary(bin) -> {name, {:ok, bin}}
          end)

        {:ok, results, nil, enrichment_cache}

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

    publish_reconciled(state, name, payload, digest, acc, @max_cas_attempts)
  end

  defp sync_one(state, name, payload, acc) when is_binary(payload) do
    sync_one(state, name, {:ok, payload}, acc)
  end

  defp publish_reconciled(_state, name, _payload, _digest, acc, 0) do
    %{acc | errors: [{name, :cas_conflict_exhausted} | acc.errors]}
  end

  defp publish_reconciled(state, name, payload, digest, acc, attempts_left) do
    case Map.fetch!(acc.manifests, name) do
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
      | versions: Map.put(acc.versions, name, existing.version)
    }
  end

  defp handle_manifest_state(state, name, payload, digest, existing, acc, attempts_left) do
    {base_version, expected_rev} =
      case existing do
        %{version: v, revision: rev} -> {v, rev}
        nil -> {0, 0}
      end

    next_version = max(base_version, Map.get(acc.versions, name, 0)) + 1

    opts =
      Keyword.merge(state.publish_opts,
        expected_revision: expected_rev,
        previous: existing && Map.get(existing, :manifest)
      )

    case SnapshotPublisher.publish_with_revision(name, next_version, payload, opts) do
      {:ok, _manifest, _new_rev} ->
        %{
          acc
          | versions: Map.put(acc.versions, name, next_version),
            published: [name | acc.published]
        }

      {:error, {:cas_conflict, _}} ->
        current = state.fetch_manifest_fun.(name)

        with {:ok, %{version: ^next_version, sha256: other}} when other != digest <-
               current do
          storage = SnapshotPublisher.storage_for(name, next_version, payload, opts)
          SnapshotPublisher.reclaim(name, next_version, storage, opts)
        end

        Logger.info("SnapshotSyncWorker manifest CAS conflict; reloading and retrying",
          snapshot: name,
          expected_revision: expected_rev,
          attempts_left: attempts_left - 1
        )

        case invoke_loader(state.loader_fun, acc.enrichment_cache) do
          {:ok, results, settings, next_cache} ->
            acc = %{acc | enrichment_cache: next_cache}

            case Map.get(results, name, {:error, :missing_snapshot}) do
              {:ok, fresh} ->
                acc = if name == "settings", do: %{acc | settings: settings}, else: acc
                acc = %{acc | manifests: Map.put(acc.manifests, name, current)}
                fresh_digest = SnapshotPublisher.sha256_hex(fresh)
                publish_reconciled(state, name, fresh, fresh_digest, acc, attempts_left - 1)

              {:error, reason} ->
                sync_one(state, name, {:error, reason}, acc)
            end

          {:error, reason} ->
            sync_one(state, name, {:error, reason}, acc)
        end

      {:error, reason} ->
        %{acc | errors: [{name, reason} | acc.errors]}
    end
  end

  defp reconcile_starrocks(state, %Settings{} = settings, settings_published?) do
    bucket_counts = StarRocksTuning.valid_bucket_counts(settings.bucket_counts || %{})

    if settings_published? or bucket_counts != state.last_bucket_counts do
      case state.starrocks_tuning_fun.(%{settings | bucket_counts: bucket_counts}) do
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

  defp ensure_buckets(state) do
    case state.ensure_buckets_fun.() do
      :ok -> {:ok, state}
      {:error, _} = err -> err
    end
  end
end

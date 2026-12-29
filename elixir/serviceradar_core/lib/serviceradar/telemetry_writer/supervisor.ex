defmodule ServiceRadar.TelemetryWriter.Supervisor do
  @moduledoc """
  Supervises the core-side processes that pair with the Rust
  `serviceradar-telemetry-writer`:

    * `ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache` - bounded ETS
      dedupe cache used by default `StateOwners.Router` callbacks;
    * `ServiceRadar.TelemetryWriter.StateOwners.LeaseManager` - fenced block
      leases for block-leased `STATE_V1` families;
    * `ServiceRadar.TelemetryWriter.HealthRegistry` - replica heartbeats and
      cluster ingestion health;
    * `ServiceRadar.TelemetryWriter.NotifyRelay` - protobuf flush notifications
      relayed to the Phoenix PubSub topics LiveViews already subscribe to;
    * `ServiceRadar.TelemetryWriter.StateStreamReconciler` - `STATE_V1` /
      `TELEMETRY_DLQ_V1` stream and durable reconciliation;
    * `ServiceRadar.TelemetryWriter.SnapshotSyncWorker` - periodic/on-boot
      publisher for all nine D8 snapshots;
    * `ServiceRadar.TelemetryWriter.StateConsumer` - supervised JetStream pull
      consumer dispatching `STATE_V1` messages into `StateOwners.Router`.

  All NATS/Repo-dependent children degrade gracefully and retry when NATS or
  CNPG is unavailable, so start order and database-free unit tests never crash.

  Disabled by default, so deployments without the Rust writer start nothing:

      config :serviceradar_core, :telemetry_writer, enabled: true

  or via the `TELEMETRY_WRITER_ENABLED=true` environment variable when the
  `:enabled` key is not explicitly set in application configuration.
  """

  use Supervisor

  alias ServiceRadar.TelemetryWriter.HealthRegistry
  alias ServiceRadar.TelemetryWriter.NotifyRelay
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker
  alias ServiceRadar.TelemetryWriter.StateConsumer
  alias ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler

  @doc "Whether the telemetry writer integration is enabled."
  @spec enabled?() :: boolean()
  def enabled? do
    case Keyword.fetch(config(), :enabled) do
      {:ok, value} when is_boolean(value) -> value
      _ -> enabled_from_env?()
    end
  end

  @doc "This supervisor's child spec when enabled, otherwise nil."
  @spec child() :: module() | nil
  def child, do: if(enabled?(), do: __MODULE__)

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    config = Keyword.merge(config(), opts)
    Supervisor.init(children(config), strategy: :one_for_one)
  end

  @doc "Child specs started for `config`."
  @spec children(keyword()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children(config) when is_list(config) do
    connect = Keyword.get(config, :connect_fun, &ServiceRadar.NATS.Connection.get/0)

    [
      {IdempotencyCache, Keyword.get(config, :idempotency_cache, [])},
      {LeaseManager, with_connect(Keyword.get(config, :lease_manager, []), connect)},
      {HealthRegistry, with_connect(Keyword.get(config, :health_registry, []), connect)},
      {NotifyRelay, with_connect(Keyword.get(config, :notify_relay, []), connect)},
      {StateStreamReconciler,
       with_connect(Keyword.get(config, :state_stream_reconciler, []), connect)},
      {SnapshotSyncWorker, with_connect(Keyword.get(config, :snapshot_sync_worker, []), connect)},
      {StateConsumer, with_connect(Keyword.get(config, :state_consumer, []), connect)}
    ]
  end

  defp with_connect(opts, connect), do: Keyword.put_new(opts, :connect_fun, connect)

  defp config, do: Application.get_env(:serviceradar_core, :telemetry_writer, [])

  @doc false
  def enabled_from_env? do
    case System.get_env("TELEMETRY_WRITER_ENABLED") do
      value when is_binary(value) ->
        String.downcase(String.trim(value)) in ["1", "true", "yes", "on"]

      _ ->
        false
    end
  end
end

defmodule ServiceRadar.TelemetryWriter.Supervisor do
  @moduledoc """
  Supervises the core-side processes that pair with the Rust
  `serviceradar-telemetry-writer`:

    * `ServiceRadar.TelemetryWriter.HealthRegistry` - replica heartbeats and
      cluster ingestion health;
    * `ServiceRadar.TelemetryWriter.NotifyRelay` - flush notifications relayed
      to the Phoenix PubSub topics LiveViews already subscribe to.

  Both subscribe to plain NATS through `ServiceRadar.NATS.Connection` and
  retry until it is available, so start order relative to the NATS supervisor
  does not matter.

  Disabled by default, so deployments without the Rust writer start nothing:

      config :serviceradar_core, :telemetry_writer, enabled: true

  `:children` in the same keyword list appends extra child specs (for example
  a state-owner consumer) without changing this module.
  """

  use Supervisor

  alias ServiceRadar.TelemetryWriter.HealthRegistry
  alias ServiceRadar.TelemetryWriter.NotifyRelay

  @doc "Whether the telemetry writer integration is enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false) == true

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
      {HealthRegistry, with_connect(Keyword.get(config, :health_registry, []), connect)},
      {NotifyRelay, with_connect(Keyword.get(config, :notify_relay, []), connect)}
    ] ++ Keyword.get(config, :children, [])
  end

  defp with_connect(opts, connect), do: Keyword.put_new(opts, :connect_fun, connect)

  defp config, do: Application.get_env(:serviceradar_core, :telemetry_writer, [])
end

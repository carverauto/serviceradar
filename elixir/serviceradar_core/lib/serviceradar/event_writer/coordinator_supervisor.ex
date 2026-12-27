defmodule ServiceRadar.EventWriter.CoordinatorSupervisor do
  @moduledoc """
  The EventWriter duties that need one owner per deployment. The coordinator
  runs this tree; every core replica, the coordinator included, also runs the
  workers under `ServiceRadar.EventWriter.Supervisor`.

  ## Children

  1. `EventWriter.ConsumerReconciler` - creates and reconciles every stream and
     durable, retires old durables and runs the stream ownership timer
  2. One `EventWriter.Pipeline` per consumer group of the streams whose
     processors rely on one writer
     (`ServiceRadar.EventWriter.Config.coordinator_stream?/1`), named
     `ServiceRadar.EventWriter.CoordinatorPipeline.<Group>`. Each group's
     batcher still runs one batch at a time. They use the node-local caches the
     worker tree on the same node owns.
  3. `EventWriter.ConsumerLagReporter` - server-side backlog of every durable,
     reported once rather than once per replica
  4. `FlowAttribution.Correlator` - the periodic flow correlation pass
  5. `Edge.AddonRecordsStream` - creates or reconciles the core-owned `ADDON_RECORDS` stream
     that add-on record projections publish to, then exits
  """

  use Supervisor

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    owned = ConsumerReconciler.default_config()

    local_children =
      if ServiceRadar.EventWriter.Supervisor.enabled?() do
        ServiceRadar.EventWriter.Supervisor.pipelines(
          [],
          Config.for_coordinator(Config.load()),
          ServiceRadar.EventWriter.CoordinatorPipeline
        )
      else
        [ServiceRadar.Edge.PipelineStats]
      end

    children =
      [{ConsumerReconciler, config: owned}] ++
        local_children ++
        [
          {ServiceRadar.EventWriter.ConsumerLagReporter, owned},
          ServiceRadar.FlowAttribution.Correlator,
          ServiceRadar.Edge.AddonRecordsStream,
          ServiceRadar.Edge.AddonReturns
        ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

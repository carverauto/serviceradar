defmodule ServiceRadar.Jobs.SelfScheduledJobKeeper do
  @moduledoc """
  Starts self-scheduling jobs again whose chain of runs was broken.

  A worker that inserts its own next run stops for good when one run is discarded,
  cancelled or lost before it did. These workers are otherwise scheduled only when
  the application starts or when a setting changes; every other self-scheduling
  worker has a scheduler like this one.
  """

  use ServiceRadar.ObanEnsureScheduled,
    workers: [
      ServiceRadar.Edge.AgentCommandCleanupWorker,
      ServiceRadar.Inventory.DeviceCleanupWorker,
      ServiceRadar.Inventory.InterfaceThresholdWorker,
      ServiceRadar.Observability.StatefulAlertCleanupWorker
    ],
    label: "Self-scheduled job"
end

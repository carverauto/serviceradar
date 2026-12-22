defmodule ServiceRadar.Inventory.EndpointPackageSetBuildWorker do
  @moduledoc """
  Builds the package sets of current scans that have none.

  These are the scans stored before sets existed, also those of hosts that no
  longer report, and scans that an older release stores during an upgrade. Once
  every current scan has a set, a run reads an empty index.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Inventory.EndpointPackageSets

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, built} = EndpointPackageSets.build_missing()
    if built > 0, do: Logger.info("Built endpoint package sets", scans: built)
    :ok
  end
end

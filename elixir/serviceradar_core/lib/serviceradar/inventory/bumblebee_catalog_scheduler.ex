defmodule ServiceRadar.Inventory.BumblebeeCatalogScheduler do
  @moduledoc """
  Coordinator-owned scheduler shim for Bumblebee catalog refresh jobs.
  """

  use ServiceRadar.ObanEnsureScheduled,
    workers: [ServiceRadar.Inventory.BumblebeeCatalogRefreshWorker],
    label: "Bumblebee catalog scheduler",
    named_start?: true
end

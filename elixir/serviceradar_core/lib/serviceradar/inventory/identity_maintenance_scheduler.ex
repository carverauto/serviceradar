defmodule ServiceRadar.Inventory.IdentityMaintenanceScheduler do
  @moduledoc """
  Ensures identity maintenance jobs stay scheduled when Oban is available:

    * `ServiceRadar.Infrastructure.AgentCertExpiryMonitor` — periodic
      agent certificate expiry monitoring
    * `ServiceRadar.Inventory.AgentLinkRepairWorker` — periodic
      agent-to-device link repair
    * `ServiceRadar.Inventory.DeviceIdentifierGcWorker` — daily identifier
      TTL garbage collection
  """

  use ServiceRadar.ObanEnsureScheduled,
    workers: [
      ServiceRadar.Infrastructure.AgentCertExpiryMonitor,
      ServiceRadar.Inventory.AgentLinkRepairWorker,
      ServiceRadar.Inventory.DeviceIdentifierGcWorker
    ],
    label: "Identity maintenance scheduling"
end

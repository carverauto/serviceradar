defmodule ServiceRadar.AgentConfig.DependencyNotifier do
  @moduledoc """
  Generic Ash notifier for cataloged agent config dependencies.

  Attach this notifier only to low-churn configuration resources. High-volume
  ingestion resources should use explicit scoped changes until their catalog
  resolvers are precise enough to avoid noisy fleet invalidations.

  SNMP target and OID writes whose changeset context sets
  `skip_snmp_config_invalidation` are ignored: the interface batch that made them
  requests one refresh after its last row.
  """

  use Ash.Notifier

  alias Ash.Notifier.Notification
  alias ServiceRadar.AgentConfig.DependencyCatalog
  alias ServiceRadar.AgentConfig.DependencyDispatcher
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  @impl Ash.Notifier
  def notify(%Notification{
        resource: resource,
        changeset: %{context: %{skip_snmp_config_invalidation: true}}
      })
      when resource in [SNMPTarget, SNMPOIDConfig], do: :ok

  def notify(%Notification{} = notification) do
    case DependencyCatalog.for_notification(notification) do
      [] ->
        :ok

      _entries ->
        DependencyDispatcher.dispatch_async(notification)
    end
  end

  def notify(_notification), do: :ok
end

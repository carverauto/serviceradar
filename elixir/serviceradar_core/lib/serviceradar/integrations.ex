defmodule ServiceRadar.Integrations do
  @moduledoc """
  Domain for external integration configuration.

  Manages configuration for data sources like Armis, SNMP, Syslog, etc.
  Configuration is stored in Postgres and delivered to agents for sync
  processing.
  """

  use Ash.Domain

  resources do
    resource ServiceRadar.Webhooks.Endpoint
    resource ServiceRadar.Webhooks.Receipt
    resource ServiceRadar.Integrations.HorizonSettings
    resource ServiceRadar.VulnerabilityService.Settings
    resource ServiceRadar.Integrations.IntegrationSource
    resource ServiceRadar.Integrations.IntegrationUpdateRun
    resource ServiceRadar.Integrations.IntegrationUpdateRunTarget
    resource ServiceRadar.Integrations.MapboxSettings
    resource ServiceRadar.Integrations.OutboundMailSettings
  end
end
